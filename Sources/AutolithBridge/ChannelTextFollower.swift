import Foundation
import BridgeCore

/// Attaches to one running channel as a structured client that answers approvals but
/// evaluates and presents nothing. It reports the assistant's text as the provider streams
/// it, when that text has become a durable record, and each approval the channel asks for.
/// While it is attached, a channel in ask mode asks before running commands instead of
/// classifying them itself; the first answer from any client or terminal wins.
final class ChannelTextFollower: @unchecked Sendable {
    struct Approval: Equatable {
        struct Option: Equatable { let value: String; let description: String }
        let id: String
        let kind: String
        let title: String
        let entry: String
        let options: [Option]
    }

    enum Event: Equatable {
        case delta(String)
        /// The streamed text is now part of the transcript, or the work it belonged to ended.
        case settled
        case approval(Approval)
        /// VALUE is the choice that settled it, empty when it was dismissed or cancelled.
        case approvalSettled(id: String, value: String)
    }

    private let lock = NSLock()
    private var connection: DaemonConnection?
    private var stopped = false

    /// Follows on a thread of its own. HANDLER runs there for each event, then FINISHED once.
    init(endpoint: DaemonConnection.Endpoint, handler: @escaping (Event) -> Void, finished: @escaping () -> Void) {
        let thread = Thread { [self] in
            defer { finished() }
            do { try follow(endpoint, handler: handler) } catch {
                if !isStopped { fputs("Channel stream ended: \(error.localizedDescription)\n", stderr) }
            }
        }
        thread.name = "Channel follower"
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
        try Self.attach(connection, token: endpoint.token, approves: true)
        while true {
            if let event = Self.event(try connection.receive()) { handler(event) }
        }
    }

    private static func attach(_ connection: DaemonConnection, token: String, approves: Bool) throws {
        try connection.send(request(token: token, approves: approves))
        try connection.setReceiveTimeout(seconds: 10)
        let greeting = try connection.receive()
        guard greeting.hasPrefix("(:ATTACHED") else {
            let reason = (try? ManagementForm.parse(Data(greeting.utf8))).flatMap { DaemonConnection.value($0, ":MESSAGE")?.string }
            throw BridgeError.invalid("The channel refused the connection: " + (reason ?? "no reason given"))
        }
        try connection.setReceiveTimeout(seconds: 0)
    }

    static func request(token: String, approves: Bool = true) -> String {
        DaemonConnection.request(token: token, operation: "client",
                                 arguments: "(:name \"autolith-bridge\" :approves-p \(approves ? "t" : "nil") :evaluates-p nil)")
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
        if packet.hasPrefix("(:APPROVAL ") {
            return (try? ManagementForm.parse(Data(packet.utf8))).flatMap(approval).map(Event.approval)
        }
        if packet.hasPrefix("(:APPROVAL-SETTLED ") {
            guard let form = try? ManagementForm.parse(Data(packet.utf8)),
                  let id = DaemonConnection.value(form, ":ID")?.string else { return nil }
            return .approvalSettled(id: id, value: DaemonConnection.value(form, ":VALUE")?.string ?? "")
        }
        return nil
    }

    static func approval(_ form: ManagementForm) -> Approval? {
        guard let id = DaemonConnection.value(form, ":ID")?.string, !id.isEmpty,
              let options = DaemonConnection.value(form, ":OPTIONS")?.list, !options.isEmpty else { return nil }
        var kind = ""
        if case .atom(let name)? = DaemonConnection.value(form, ":KIND") {
            kind = name.hasPrefix(":") ? String(name.dropFirst()).lowercased() : name.lowercased()
        }
        // Each option is a bare property list, without a leading keyword naming a packet.
        func field(_ option: ManagementForm, _ key: String) -> ManagementForm? {
            DaemonConnection.value(.list([.atom(":OPTION")] + (option.list ?? [])), key)
        }
        let choices = options.compactMap { option -> Approval.Option? in
            guard let value = field(option, ":VALUE")?.string, !value.isEmpty else { return nil }
            return Approval.Option(value: value, description: field(option, ":DESCRIPTION")?.string ?? "")
        }
        guard choices.count == options.count else { return nil }
        return Approval(id: id, kind: kind,
                        title: DaemonConnection.value(form, ":TITLE")?.string ?? "",
                        entry: DaemonConnection.value(form, ":ENTRY")?.string ?? "",
                        options: choices)
    }

    // MARK: Answering

    static func answerPacket(id: Int, approval: String, value: String) -> String {
        "(:answer :id \(id) :approval \(ManagementForm.quote(approval)) :value \(ManagementForm.quote(value)))"
    }

    /// Answers APPROVAL in the channel at ENDPOINT over a short connection of its own, which
    /// does not approve and so never holds an approval open. Returns whether the answer won:
    /// false when the approval was already settled or does not offer VALUE.
    static func answer(endpoint: DaemonConnection.Endpoint, approval: String, value: String) throws -> Bool {
        let connection = try DaemonConnection(port: endpoint.port)
        defer { connection.shutdown() }
        try attach(connection, token: endpoint.token, approves: false)
        try connection.setReceiveTimeout(seconds: 10)
        try connection.send(answerPacket(id: 1, approval: approval, value: value))
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let packet = try connection.receive()
            guard packet.hasPrefix("(:REPLY "), let form = try? ManagementForm.parse(Data(packet.utf8)),
                  case .atom("1")? = DaemonConnection.value(form, ":ID") else { continue }
            if let error = DaemonConnection.value(form, ":ERROR")?.string { throw BridgeError.invalid(error) }
            guard case .atom(let accepted)? = DaemonConnection.value(form, ":ACCEPTED-P") else { return false }
            return accepted.uppercased() == "T"
        }
        throw BridgeError.invalid("The channel did not answer in time.")
    }
}
