import Foundation
import BridgeCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One TCP connection to a loopback endpoint of the world: the world itself or one of
/// its channels. A frame is a decimal character count, a newline and a printed packet;
/// the count is in Unicode characters, as SBCL counts them.
final class DaemonConnection: @unchecked Sendable {
    struct Endpoint: Equatable {
        let port: UInt16
        let token: String
    }

    /// The world's own packet limit.
    static let maximumPacketCharacters = 8 * 1024 * 1024

    private let descriptor: Int32
    private var buffer: [UInt8] = []
    private var start = 0

    init(port: UInt16) throws {
        #if canImport(Darwin)
        descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #else
        descriptor = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw BridgeError.invalid("Cannot create a world socket.") }
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            close(descriptor); throw BridgeError.invalid("Cannot configure a world socket.")
        }
        var address = sockaddr_in()
        #if canImport(Darwin)
        var enabled: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            close(descriptor); throw BridgeError.invalid("Cannot configure a world socket.")
        }
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let descriptor = self.descriptor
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
            close(descriptor); throw BridgeError.invalid("Cannot connect to the world.")
        }
    }

    deinit { close(descriptor) }

    /// Ends the connection from any thread; a blocked `receive` then fails.
    func shutdown() {
        #if canImport(Darwin)
        _ = Darwin.shutdown(descriptor, SHUT_RDWR)
        #else
        _ = Glibc.shutdown(descriptor, Int32(SHUT_RDWR))
        #endif
    }

    func setReceiveTimeout(seconds: Int) throws {
        var timeout = timeval()
        timeout.tv_sec = seconds
        guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw BridgeError.invalid("Cannot configure a world socket.")
        }
    }

    func send(_ payload: String) throws {
        try write(Self.frame(payload))
    }

    static func frame(_ payload: String) -> Data {
        Data("\(payload.unicodeScalars.count)\n\(payload)".utf8)
    }

    /// The next packet's printed text.
    func receive() throws -> String {
        // Indices into the buffer must stay valid while one packet is read, so compact only here.
        if start == buffer.count { buffer.removeAll(keepingCapacity: true); start = 0 }
        else if start > 65_536 { buffer.removeFirst(start); start = 0 }
        var newline = buffer[start...].firstIndex(of: 10)
        while newline == nil {
            guard buffer.count - start < 9 else { throw BridgeError.invalid("Invalid world frame header.") }
            try fill()
            newline = buffer[start...].firstIndex(of: 10)
        }
        let header = buffer[start..<newline!]
        guard !header.isEmpty, header.count <= 8, header.allSatisfy({ (48...57).contains($0) }),
              let characters = Int(String(decoding: header, as: UTF8.self)),
              characters > 0, characters <= Self.maximumPacketCharacters else {
            throw BridgeError.invalid("Invalid world frame header.")
        }
        let first = newline! + 1
        var end = first, remaining = characters
        while remaining > 0 {
            while end >= buffer.count { try fill() }
            let lead = buffer[end]
            let width = lead < 0x80 ? 1 : lead >= 0xF0 ? 4 : lead >= 0xE0 ? 3 : lead >= 0xC0 ? 2 : 0
            guard width > 0 else { throw BridgeError.invalid("World packets must be UTF-8.") }
            while end + width > buffer.count { try fill() }
            end += width
            remaining -= 1
        }
        guard let text = String(bytes: buffer[first..<end], encoding: .utf8) else {
            throw BridgeError.invalid("World packets must be UTF-8.")
        }
        start = end
        return text
    }

    private func fill() throws {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = recv(descriptor, &chunk, chunk.count, 0)
            if count < 0 && errno == EINTR { continue }
            if count == 0 { throw BridgeError.invalid("The world closed the connection.") }
            guard count > 0 else { throw BridgeError.invalid("The world stopped answering.") }
            buffer.append(contentsOf: chunk[0..<count])
            return
        }
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                #if canImport(Darwin)
                let sent = Darwin.send(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                #else
                let sent = Glibc.send(descriptor, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, Int32(MSG_NOSIGNAL))
                #endif
                if sent < 0 && errno == EINTR { continue }
                guard sent > 0 else { throw BridgeError.invalid("Cannot write to the world.") }
                offset += sent
            }
        }
    }

    // MARK: Packets

    /// A world-terminal request; ARGUMENTS is printed property-list source.
    static func request(token: String, operation: String, arguments: String) -> String {
        "(:world-terminal-request :version 1 :token \(ManagementForm.quote(token)) :operation :\(operation) :arguments \(arguments))"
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

    // MARK: Endpoint records

    /// `<state-root>/world/endpoints/world.sexp` names the world's endpoint, and
    /// `<state-root>/world/endpoints/channels/<id>.sexp` each running channel's.
    static func worldRecord(stateRoot: URL) -> URL {
        stateRoot.appendingPathComponent("world/endpoints/world.sexp")
    }

    static func channelRecord(stateRoot: URL, channel: String) -> URL? {
        guard (1...64).contains(channel.utf8.count),
              channel.utf8.allSatisfy({ isalnum(Int32($0)) != 0 || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") }) else {
            return nil
        }
        return stateRoot.appendingPathComponent("world/endpoints/channels/\(channel).sexp")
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
}
