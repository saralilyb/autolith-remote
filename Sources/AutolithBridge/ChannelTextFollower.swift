import Foundation
import BridgeCore

/// Attaches to one running channel as a structured client that only listens: it answers
/// no approvals, evaluates nothing and presents nothing. It reports the assistant's text
/// as the provider streams it, and when that text has become a durable record.
final class ChannelTextFollower: @unchecked Sendable {
    enum Event: Equatable {
        case delta(String)
        /// The streamed text is now part of the transcript, or the work it belonged to ended.
        case settled
    }

    private let lock = NSLock()
    private var connection: DaemonConnection?
    private var stopped = false

    /// Follows on a thread of its own. HANDLER runs there for each event, then FINISHED once.
    init(endpoint: DaemonConnection.Endpoint, handler: @escaping (Event) -> Void, finished: @escaping () -> Void) {
        let thread = Thread { [self] in
            defer { finished() }
            do { try follow(endpoint, handler: handler) } catch {
                if !isStopped { fputs("Channel text stream ended: \(error.localizedDescription)\n", stderr) }
            }
        }
        thread.name = "Channel text follower"
        thread.start()
    }

    func stop() {
        lock.lock()
        stopped = true
        let connection = self.connection
        lock.unlock()
        connection?.shutdown()
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func follow(_ endpoint: DaemonConnection.Endpoint, handler: (Event) -> Void) throws {
        let connection = try DaemonConnection(port: endpoint.port)
        lock.lock()
        self.connection = connection
        let stoppedEarly = stopped
        lock.unlock()
        if stoppedEarly { return }
        try connection.send(Self.request(token: endpoint.token))
        try connection.setReceiveTimeout(seconds: 10)
        let greeting = try connection.receive()
        guard greeting.hasPrefix("(:ATTACHED") else {
            let reason = (try? ManagementForm.parse(Data(greeting.utf8))).flatMap { DaemonConnection.value($0, ":MESSAGE")?.string }
            throw BridgeError.invalid("The channel refused the text stream: " + (reason ?? "no reason given"))
        }
        try connection.setReceiveTimeout(seconds: 0)
        while true {
            if let event = Self.event(try connection.receive()) { handler(event) }
        }
    }

    static func request(token: String) -> String {
        DaemonConnection.request(token: token, operation: "client",
                                 arguments: "(:name \"autolith-bridge\" :approves-p nil :evaluates-p nil)")
    }

    /// Records can be megabytes of printed data; only their leading keywords are read.
    static func event(_ packet: String) -> Event? {
        if packet.hasPrefix("(:TEXT ") {
            guard let form = try? ManagementForm.parse(Data(packet.utf8)),
                  let delta = DaemonConnection.value(form, ":DELTA")?.string, !delta.isEmpty else { return nil }
            return .delta(delta)
        }
        if packet.hasPrefix("(:RECORD :RECORD (:PROVIDER-ITEM ") || packet.hasPrefix("(:WORK-FINISHED ") {
            return .settled
        }
        return nil
    }
}
