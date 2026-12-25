import Foundation
import BridgeCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Native world packets use a keyword followed by a property list. Nested
/// records omit the leading keyword. Validate each entire record before use.
extension ManagementForm {
    typealias Fields = [String: ManagementForm]

    var atom: String? { if case .atom(let value) = self { return value }; return nil }
    var unsigned: UInt64? { atom.flatMap(UInt64.init) }
    var isNull: Bool { self == .atom("nil") || self == .list([]) }

    func record(packet: Bool = false) throws -> Fields {
        guard let items = list, !packet || items.first?.atom?.first == ":",
              items.count % 2 == (packet ? 1 : 0) else {
            throw BridgeError.invalid("Invalid world record.")
        }
        var fields = Fields()
        for index in stride(from: packet ? 1 : 0, to: items.count, by: 2) {
            guard let key = items[index].atom, key.first == ":", fields[key] == nil else {
                throw BridgeError.invalid("Invalid or repeated world field.")
            }
            fields[key] = items[index + 1]
        }
        return fields
    }

    /// Preserve numbers in opaque fields without evaluating Lisp syntax.
    static func isWorldAtom(_ atom: String) -> Bool {
        if atom.hasPrefix(":") {
            return atom.utf8.count > 1 && atom.utf8.dropFirst().allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }
        }
        if atom.lowercased() == "nil" || atom.lowercased() == "t" { return true }
        if atom.utf8.allSatisfy({ (48...57).contains($0) }) { return true }
        return atom.range(of: #"^[+-]?[0-9]+(?:/\+?0*[1-9][0-9]*|(?:\.[0-9]*)?(?:[eEsSfFdDlL][+-]?[0-9]+)?)$"#,
                          options: .regularExpression) != nil
    }
}

/// One native v2 subscription per loopback connection. The feed and
/// individual channel followers can be disconnected independently.
final class DaemonConnection: @unchecked Sendable {
    struct Endpoint: Equatable {
        let port: UInt16
        let serverID: String
    }

    enum Packet {
        case event(String, ManagementForm)
        case reply(UInt64, ManagementForm)
        case rejected(UInt64, String)
    }

    private let endpoint: Endpoint
    private var channel: String?
    private var epoch = ""
    private var cursor: UInt64 = 0
    private var operationScope = ""
    private var operationCounter: UInt64 = 0
    private var requestID: UInt64 = 2
    private var ready = false

    private let descriptor: Int32
    private var buffer: [UInt8] = []
    private var start = 0

    init(_ endpoint: Endpoint) throws {
        self.endpoint = endpoint
        #if canImport(Darwin)
        descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #else
        descriptor = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard descriptor >= 0 else { throw BridgeError.invalid("Cannot create a world socket.") }
        // A stalled peer must not hold the channel's writer lock indefinitely.
        var timeout = timeval()
        timeout.tv_sec = 2
        guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw BridgeError.invalid("Cannot configure a world socket.")
        }
        var address = sockaddr_in()
        #if canImport(Darwin)
        var enabled: Int32 = 1
        guard setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw BridgeError.invalid("Cannot configure a world socket.")
        }
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = endpoint.port.bigEndian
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
            throw BridgeError.invalid("Cannot connect to the world.")
        }
    }

    // Swift also runs deinit when the fully initialized socket fails to connect.
    deinit { if descriptor >= 0 { close(descriptor) } }

    /// Ends the connection from any thread; a blocked `receive` then fails.
    func shutdown() {
        #if canImport(Darwin)
        _ = Darwin.shutdown(descriptor, SHUT_RDWR)
        #else
        _ = Glibc.shutdown(descriptor, Int32(SHUT_RDWR))
        #endif
    }

    private func setReceiveTimeout(seconds: Int) throws {
        var timeout = timeval()
        timeout.tv_sec = seconds
        guard setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw BridgeError.invalid("Cannot configure a world socket.")
        }
    }

    static func frame(_ payload: String) -> Data {
        var size = UInt32(payload.utf8.count).bigEndian
        var data = withUnsafeBytes(of: &size) { Data($0) }
        data.append(contentsOf: payload.utf8)
        return data
    }

    /// The wire limit is UInt32.max. Reject packets larger than the bridge's
    /// parser can consume before allocating space for their payloads.
    private func receive() throws -> ManagementForm {
        if start == buffer.count { buffer.removeAll(keepingCapacity: true); start = 0 }
        else if start > 65_536 { buffer.removeFirst(start); start = 0 }
        while buffer.count - start < 4 { try fill() }
        let count = buffer[start..<(start + 4)].reduce(0) { ($0 << 8) | Int($1) }
        guard (1...33_554_432).contains(count) else { throw BridgeError.invalid("Invalid world frame length.") }
        start += 4
        let end = start + count
        while end > buffer.count { try fill() }
        defer { start = end }
        return try ManagementForm.parse(Data(buffer[start..<end]), world: true)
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

    /// Never open a stopped channel just to watch it. Omitting :incarnation
    /// subscribes to the current host or fails if there isn't one.
    func subscribe(channel: String? = nil) throws -> ManagementForm.Fields {
        try setReceiveTimeout(seconds: 10)
        let capabilities = channel == nil ? "nil" : "(:approvals)"
        try write(Self.frame("(:hello :id 1 :versions (2) :capabilities \(capabilities))"))
        let hello = try result(1)
        guard hello[":version"] == .atom("2"), hello[":server-id"]?.string == endpoint.serverID,
              let scope = hello[":operation-scope"]?.string, (1...1024).contains(scope.utf8.count),
              let counter = hello[":operation-counter"]?.unsigned,
              channel == nil || hello[":capabilities"]?.list?.contains(.atom(":approvals")) == true else {
            throw BridgeError.invalid("The world identity, version or capabilities did not match.")
        }
        self.channel = channel
        operationScope = scope
        operationCounter = counter
        let options: String
        if let channel {
            options = ":channel-id \(ManagementForm.quote(channel)) :approves-p t "
                + ":topics (:transcript :work-finished :interaction-opened :interaction-updated :interaction-settled)"
        } else {
            options = ":topics (:world-changed)"
        }
        try write(Self.frame("(:subscribe :id 2 :subscription-id \"1\" \(options))"))
        let cut = try result(2)
        guard cut[":status"] == .atom(":fresh"), let epoch = cut[":epoch"]?.string, !epoch.isEmpty,
              let cursor = cut[":cursor"]?.unsigned, let snapshot = try cut[":snapshot"]?.record() else {
            throw BridgeError.invalid("Invalid world subscription snapshot.")
        }
        self.epoch = epoch
        self.cursor = cursor
        guard case .event(":subscription-ready", _) = try next() else {
            throw BridgeError.invalid("World subscription did not become ready.")
        }
        ready = true
        try setReceiveTimeout(seconds: 0)
        return snapshot
    }

    private func result(_ expected: UInt64) throws -> ManagementForm.Fields {
        guard case .reply(let id, let result) = try next(), id == expected else {
            throw BridgeError.invalid("The world refused the subscription.")
        }
        return try result.record()
    }

    /// The channel follower serializes writers. Allocate both counters in
    /// wire order, and never replay a mutation after a disconnect.
    func interaction(id: String, revision: UInt64, value: String? = nil, entryOnly: Bool = false) throws -> UInt64 {
        guard let channel, ready, requestID < UInt64.max, operationCounter < UInt64.max else {
            throw BridgeError.invalid("The world subscription is unavailable.")
        }
        requestID += 1
        let fields = ":id \(requestID) :channel-id \(ManagementForm.quote(channel)) :subscription-id \"1\" "
            + ":interaction-id \(ManagementForm.quote(id)) :revision \(revision)"
        if let value {
            operationCounter += 1
            let operation = ManagementForm.quote("\(operationScope):\(operationCounter)")
            let choice = ManagementForm.quote(value)
            try write(Self.frame("(:answer-interaction \(fields) :operation-id \(operation) :action :choose :value \(choice))"))
        } else {
            try write(Self.frame("(:interaction-detail \(fields) :limit 16384 :entry-only-p \(entryOnly ? "t" : "nil"))"))
        }
        return requestID
    }

    /// Only the reader thread consumes responses, including replies that
    /// arrive between channel events. Reject stale or misrouted packets.
    func next() throws -> Packet {
        while true {
            let form = try receive()
            let fields = try form.record(packet: true)
            switch form.list?.first?.atom {
            case ":reply":
                guard let id = fields[":id"]?.unsigned, id > 0,
                      (fields[":result"] == nil) != (fields[":error"] == nil) else {
                    throw BridgeError.invalid("Invalid world reply.")
                }
                if let result = fields[":result"] { return .reply(id, result) }
                guard let code = try fields[":error"]?.record()[":code"]?.atom else {
                    throw BridgeError.invalid("Invalid world error.")
                }
                return .rejected(id, code)
            case ":event":
                guard fields[":subscription-id"] == .string("1"), fields[":channel-id"] == channel.map(ManagementForm.string),
                      fields[":epoch"] == .string(epoch), let position = fields[":cursor"]?.unsigned,
                      let topic = fields[":topic"]?.atom, topic.first == ":", let data = fields[":data"] else {
                    throw BridgeError.invalid("Invalid world event route.")
                }
                if topic == ":subscription-closed" { throw BridgeError.invalid("The world closed the subscription.") }
                if ready {
                    guard topic != ":subscription-ready", position > cursor else {
                        throw BridgeError.invalid("Out-of-order world event.")
                    }
                } else {
                    guard topic == ":subscription-ready", position == cursor, data.isNull else {
                        throw BridgeError.invalid("Invalid world subscription boundary.")
                    }
                }
                cursor = position
                return .event(topic, data)
            default:
                continue
            }
        }
    }
}
