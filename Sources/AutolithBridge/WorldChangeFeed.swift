import Foundation
import BridgeCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Follows the world server's read-only change feed, the `:watch-world` subscription
/// Autolith's own sidebar uses. A `(:world-changed ...)` packet says that something in
/// the world changed, not what, so observers re-read what they show. While the feed is
/// down, `connected` is false and observers poll instead.
final class WorldChangeFeed: @unchecked Sendable {
    struct Endpoint: Equatable {
        let port: UInt16
        let token: String
    }

    private let lock = NSLock()
    private let endpoint: () throws -> Endpoint
    private var currentGeneration: UInt64 = 0
    private var isConnected = false
    private var observers: [UUID: () -> Void] = [:]
    private var started = false

    init(endpoint: @escaping () throws -> Endpoint) { self.endpoint = endpoint }

    /// The world listens on a new port each time it starts, so the record is read for every connection.
    convenience init(record: URL) {
        self.init { try Self.endpoint(record: record) }
    }

    /// `<state-root>/world/endpoints/world.sexp`, next to the management socket's `<state-root>/management`.
    static func record(stateRoot: URL) -> URL {
        stateRoot.appendingPathComponent("world/endpoints/world.sexp")
    }

    /// Advances with every change notice and every attachment, since changes may have been missed while detached.
    var generation: UInt64 { lock.lock(); defer { lock.unlock() }; return currentGeneration }
    var connected: Bool { lock.lock(); defer { lock.unlock() }; return isConnected }

    /// HANDLER runs on the feed's thread after each generation or connection change.
    /// Keep it short and continue on your own queue.
    func observe(_ handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        lock.lock(); observers[id] = handler; lock.unlock()
        return id
    }

    /// Runs HANDLER on the serial QUEUE after changes, at most once per INTERVAL, and once more
    /// after the last change of a burst.
    @discardableResult
    func observe(atMostEvery interval: TimeInterval, on queue: DispatchQueue, _ handler: @escaping () -> Void) -> UUID {
        var scheduled = false
        var last = DispatchTime(uptimeNanoseconds: 0)
        return observe {
            queue.async {
                guard !scheduled else { return }
                scheduled = true
                queue.asyncAfter(deadline: max(.now(), last + interval)) {
                    scheduled = false
                    last = .now()
                    handler()
                }
            }
        }
    }

    func removeObserver(_ id: UUID) {
        lock.lock(); observers[id] = nil; lock.unlock()
    }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        let thread = Thread { [self] in run() }
        thread.name = "World change feed"
        thread.start()
    }

    private func run() {
        var delay: TimeInterval = 1
        var reported = false
        while true {
            do {
                try follow {
                    delay = 1; reported = false
                    fputs("Following the world change feed.\n", stderr)
                }
            } catch {
                if !reported {
                    fputs("World change feed unavailable, polling instead: \(error.localizedDescription)\n", stderr)
                    reported = true
                }
            }
            update(connected: false)
            Thread.sleep(forTimeInterval: delay)
            delay = min(30, delay * 2)
        }
    }

    private func follow(onAttached: () -> Void) throws {
        let endpoint = try endpoint()
        let descriptor = try Self.connect(port: endpoint.port)
        defer { close(descriptor) }
        try Self.write(descriptor, Self.frame(Self.request(token: endpoint.token)))
        try Self.setReceiveTimeout(descriptor, seconds: 10)
        var reader = FrameReader(descriptor: descriptor)
        let greeting = try reader.next()
        guard Self.head(greeting) == ":ATTACHED" else {
            throw BridgeError.invalid("The world refused the change feed: " + (Self.value(greeting, ":MESSAGE")?.string ?? "no reason given"))
        }
        // Quiet worlds stay silent for hours; the world closes the socket when it stops.
        try Self.setReceiveTimeout(descriptor, seconds: 0)
        update(connected: true)
        onAttached()
        while true {
            guard Self.head(try reader.next()) == ":WORLD-CHANGED" else {
                throw BridgeError.invalid("Unexpected world change packet.")
            }
            update(changed: true)
        }
    }

    private func update(connected: Bool? = nil, changed: Bool = false) {
        lock.lock()
        let wasConnected = isConnected
        if let connected { isConnected = connected }
        if changed || (isConnected && !wasConnected) { currentGeneration &+= 1 }
        let handlers = changed || isConnected != wasConnected ? Array(observers.values) : []
        lock.unlock()
        handlers.forEach { $0() }
    }

    // MARK: Protocol

    static func request(token: String) -> String {
        "(:world-terminal-request :version 1 :token \(ManagementForm.quote(token)) :operation :watch-world"
            + " :arguments (:name \"autolith-bridge\" :approves-p nil))"
    }

    /// A daemon frame is a decimal character count, a newline and the printed packet.
    /// Every packet of this feed is ASCII, so characters and bytes agree.
    static func frame(_ payload: String) -> Data {
        Data("\(payload.utf8.count)\n\(payload)".utf8)
    }

    /// The packet's leading keyword, upper-cased as SBCL prints it.
    static func head(_ form: ManagementForm) -> String? {
        guard case .atom(let name)? = form.list?.first else { return nil }
        return name.uppercased()
    }

    /// The value after KEY in a keyword packet, compared without case.
    static func value(_ form: ManagementForm, _ key: String) -> ManagementForm? {
        guard let values = form.list, values.count % 2 == 1 else { return nil }
        for index in stride(from: 1, to: values.count, by: 2) {
            if case .atom(let name) = values[index], name.uppercased() == key { return values[index + 1] }
        }
        return nil
    }

    static func endpoint(record: URL) throws -> Endpoint {
        try endpoint(ManagementForm.parse(PrivateFile.readSecret(at: record, maximumBytes: 4096)))
    }

    /// Accepts only a loopback record whose serving process is alive and ours to signal.
    static func endpoint(_ form: ManagementForm, processAlive: (Int32) -> Bool = { kill($0, 0) == 0 }) throws -> Endpoint {
        guard head(form) == ":LOCALGROUP-ENDPOINT",
              case .atom(let portText)? = value(form, ":PORT"), let port = UInt16(portText), port > 0,
              value(form, ":ADDRESS")?.string == "127.0.0.1",
              let token = value(form, ":TOKEN")?.string, (16...512).contains(token.utf8.count),
              token.utf8.allSatisfy({ $0 < 0x80 && isalnum(Int32($0)) != 0 }) else {
            throw BridgeError.invalid("The world endpoint record is not a loopback endpoint with a token.")
        }
        guard case .atom(let pidText)? = value(form, ":PID"), let pid = Int32(pidText), pid > 0, processAlive(pid) else {
            throw BridgeError.invalid("The world endpoint record names no running world.")
        }
        return Endpoint(port: port, token: token)
    }

    // MARK: Socket

    private static func connect(port: UInt16) throws -> Int32 {
        #if canImport(Darwin)
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #else
        let descriptor = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw BridgeError.invalid("Cannot create the world change socket.") }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            close(descriptor); throw BridgeError.invalid("Cannot configure the world change socket.")
        }
        var address = sockaddr_in()
        #if canImport(Darwin)
        var enabled: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(descriptor); throw BridgeError.invalid("Cannot configure the world change socket.")
        }
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Darwin)
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                Glibc.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        guard result == 0 else {
            close(descriptor); throw BridgeError.invalid("Cannot connect to the world change feed.")
        }
        return descriptor
    }

    private static func setReceiveTimeout(_ descriptor: Int32, seconds: Int) throws {
        var timeout = timeval()
        timeout.tv_sec = seconds
        guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw BridgeError.invalid("Cannot configure the world change socket.")
        }
    }

    private static func write(_ descriptor: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                #if canImport(Darwin)
                let sent = Darwin.send(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                #else
                let sent = Glibc.send(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, Int32(MSG_NOSIGNAL))
                #endif
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { throw BridgeError.invalid("Cannot write to the world change feed.") }
                offset += sent
            }
        }
    }

    struct FrameReader {
        static let maximumPacket = 4096
        let descriptor: Int32
        private var buffer: [UInt8] = []

        init(descriptor: Int32) { self.descriptor = descriptor }

        mutating func next() throws -> ManagementForm {
            var newline = buffer.firstIndex(of: 10)
            while newline == nil {
                guard buffer.count < 9 else { throw BridgeError.invalid("Invalid world change frame header.") }
                try fill()
                newline = buffer.firstIndex(of: 10)
            }
            let header = buffer[..<newline!]
            guard !header.isEmpty, header.count <= 8, header.allSatisfy({ (48...57).contains($0) }),
                  let size = Int(String(decoding: header, as: UTF8.self)), size > 0, size <= Self.maximumPacket else {
                throw BridgeError.invalid("Invalid world change frame header.")
            }
            let start = newline! + 1
            while buffer.count - start < size { try fill() }
            let payload = Array(buffer[start..<start + size])
            buffer.removeFirst(start + size)
            guard payload.allSatisfy({ $0 < 0x80 }) else { throw BridgeError.invalid("World change packets must be ASCII.") }
            return try ManagementForm.parse(Data(payload))
        }

        private mutating func fill() throws {
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = recv(descriptor, &chunk, chunk.count, 0)
                if count < 0 && errno == EINTR { continue }
                if count == 0 { throw BridgeError.invalid("The world closed the change feed.") }
                guard count > 0 else { throw BridgeError.invalid("The world change feed stopped answering.") }
                buffer.append(contentsOf: chunk[0..<count])
                return
            }
        }
    }
}
