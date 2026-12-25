import Foundation
import BridgeCore

/// Each approval shown by the app has a one-use ID tied to the exact
/// subscription and interaction revision that supplied its choices.
final class ApprovalRoutes: @unchecked Sendable {
    private struct Route {
        let approval: ChannelTextFollower.Approval
        weak var follower: ChannelTextFollower?
    }

    private let lock = NSLock()
    private var routes: [String: Route] = [:]

    fileprivate func publish(_ approval: ChannelTextFollower.Approval, on follower: ChannelTextFollower) {
        lock.lock(); defer { lock.unlock() }
        routes[approval.id] = Route(approval: approval, follower: follower)
    }

    fileprivate func dismiss(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        routes[id] = nil
    }

    func answer(channel: String, id: String, value: String, context: BackendRequestContext) throws -> Bool {
        try context.check()
        lock.lock()
        guard let route = routes[id], let follower = route.follower, follower.channel == channel,
              route.approval.options.contains(where: { $0.value == value }) else {
            lock.unlock()
            return false
        }
        routes[id] = nil
        lock.unlock()
        return try follower.answer(route.approval, value: value, context: context)
    }
}

/// A native channel subscription. Its reader owns the draft, interaction
/// queue and detail requests. Only answer requests cross threads.
final class ChannelTextFollower: @unchecked Sendable {
    struct Approval: Equatable {
        struct Option: Equatable { let value: String; let description: String }
        let id = UUID().uuidString
        let interaction: String
        let revision: UInt64
        let kind: String
        let title: String
        var entry: String
        var options: [Option]
        var needsDetail: Bool
    }

    enum Event: Equatable {
        case delta(String)
        case settled
        case approval(Approval)
        case approvalSettled(id: String, value: String)
    }

    private final class Answer {
        let approval: Approval
        let value: String
        let done = DispatchSemaphore(value: 0)
        var accepted: Bool?

        init(_ approval: Approval, _ value: String) {
            self.approval = approval
            self.value = value
        }
    }

    let channel: String
    private let approvals: ApprovalRoutes
    private let handler: (Event) -> Void
    private let lock = NSLock()
    private var connection: DaemonConnection?
    private var stopped = false
    private var answers: [UInt64: Answer] = [:]

    private var draft = Draft()
    private var offers: [Approval] = []
    private var visibleID: String?
    private var details: [UInt64: String] = [:]

    init(endpoint: DaemonConnection.Endpoint, channel: String, approvals: ApprovalRoutes,
         handler: @escaping (Event) -> Void, finished: @escaping () -> Void) {
        self.channel = channel
        self.approvals = approvals
        self.handler = handler
        let thread = Thread { [self] in
            defer {
                stop()
                if let visibleID { approvals.dismiss(visibleID) }
                finished()
            }
            do { try follow(endpoint) } catch {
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
        self.connection = nil
        let waiting = answers
        answers.removeAll()
        lock.unlock()
        connection?.shutdown()
        for answer in waiting.values { answer.done.signal() }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    private func follow(_ endpoint: DaemonConnection.Endpoint) throws {
        let connection = try DaemonConnection(endpoint)
        lock.lock()
        self.connection = connection
        let stoppedEarly = stopped
        lock.unlock()
        if stoppedEarly { return }
        let snapshot = try connection.subscribe(channel: channel)
        try draft.insert(snapshot[":streams"], handler)
        let state = try snapshot[":state"]?.record()
        for descriptor in state?[":interactions"]?.list ?? [] { try offer(descriptor) }
        while !isStopped {
            switch try connection.next() {
            case .event(":transcript", let data):
                try draft.apply(data, handler)
            case .event(":work-finished", _):
                draft.settle(handler)
            case .event(":interaction-opened", let data), .event(":interaction-updated", let data):
                try offer(data)
            case .event(":interaction-settled", let data):
                let fields = try data.record()
                guard let offer = offers.first(where: {
                    $0.interaction == fields[":id"]?.string && $0.revision == fields[":revision"]?.unsigned
                }) else { continue }
                // Native settlements omit the choice. Wait for our own receipt
                // before attributing it to this client.
                lock.lock()
                let answering = answers.values.contains { $0.approval.id == offer.id }
                lock.unlock()
                if !answering { dismiss(offer.id) }
            case .event:
                break
            case .reply(let id, let result):
                try reply(id, result: try result.record())
            case .rejected(let id, let code):
                guard code == ":conflict" || (code == ":invalid-arguments" && details[id] == nil) else {
                    throw BridgeError.invalid("The world refused an interaction request.")
                }
                try reply(id, result: nil)
            }
        }
    }

    // MARK: Streamed assistant messages

    struct Draft {
        private var id: ManagementForm?
        private var offset: UInt64 = 0

        mutating func insert(_ records: ManagementForm?, _ emit: (Event) -> Void) throws {
            for row in records?.list ?? [] {
                let record = try row.record()
                guard record[":kind"] == .atom(":message"), let data = try record[":data"]?.record(),
                      data[":active-p"] == .atom("t"), data[":role"] == .atom(":assistant"),
                      let key = record[":id"], !key.isNull, let text = data[":text"]?.string else { continue }
                settle(emit)
                id = key
                offset = data[":start"]?.unsigned ?? 0
                try advance(text)
                if !text.isEmpty { emit(.delta(text)) }
            }
        }

        mutating func apply(_ data: ManagementForm, _ emit: (Event) -> Void) throws {
            let fields = try data.record()
            switch fields[":op"] {
            case .atom(":insert"):
                try insert(fields[":records"], emit)
            case .atom(":append"):
                guard let id, fields[":id"] == id else { return }
                guard fields[":offset"]?.unsigned == offset, let text = fields[":text"]?.string else {
                    throw BridgeError.invalid("Assistant stream offset mismatch.")
                }
                try advance(text)
                if !text.isEmpty { emit(.delta(text)) }
            case .atom(":replace"):
                guard let id, fields[":remove-ids"]?.list?.contains(id) == true else { return }
                for stream in fields[":streams"]?.list ?? [] {
                    let link = try stream.record()
                    if link[":id"] == id, link[":more-p"] == .atom("t") { return }
                }
                settle(emit)
            default:
                break
            }
        }

        private mutating func advance(_ text: String) throws {
            let (next, overflow) = offset.addingReportingOverflow(UInt64(text.unicodeScalars.count))
            guard !overflow else { throw BridgeError.invalid("Invalid assistant stream offset.") }
            offset = next
        }

        mutating func settle(_ emit: (Event) -> Void) {
            guard id != nil else { return }
            id = nil
            emit(.settled)
        }
    }

    // MARK: Approval interactions

    private func offer(_ descriptor: ManagementForm) throws {
        let fields = try descriptor.record()
        guard fields[":kind"] == .atom(":approval") else { return }
        guard let interaction = fields[":id"]?.string, (1...1024).contains(interaction.utf8.count),
              let revision = fields[":revision"]?.unsigned, revision > 0,
              let content = try fields[":content"]?.record(), let kind = content[":kind"]?.atom,
              try fields[":actions"]?.list?.contains(where: { try $0.record()[":id"] == .atom(":choose") }) == true,
              let choices = content[":choices"]?.list, (1...16).contains(choices.count) else {
            throw BridgeError.invalid("Invalid approval descriptor.")
        }
        let options = try choices.map { choice -> Approval.Option in
            let row = try choice.record()
            guard let value = row[":id"]?.string, (1...64).contains(value.utf8.count) else {
                throw BridgeError.invalid("Invalid approval choice.")
            }
            return .init(value: value, description: row[":description"]?.string ?? "")
        }
        guard Set(options.map(\.value)).count == options.count else { throw BridgeError.invalid("Duplicate approval choice.") }
        if let prior = offers.first(where: { $0.interaction == interaction }) {
            guard revision > prior.revision else { return }
            dismiss(prior.id)
        }
        let approval = Approval(interaction: interaction, revision: revision, kind: String(kind.dropFirst()),
                                title: fields[":title"]?.string ?? "", entry: content[":entry"]?.string ?? "",
                                options: options, needsDetail: fields[":detail-available-p"] == .atom("t"))
        offers.append(approval)
        if approval.needsDetail {
            // The descriptor contains a preview. Commands and external tools
            // include the exact command or complete argument JSON in :entry.
            lock.lock(); defer { lock.unlock() }
            guard let connection, !stopped else { return }
            let id = try connection.interaction(id: interaction, revision: revision, entryOnly: content[":entry"]?.string != nil)
            details[id] = approval.id
        }
        presentNext()
    }

    private func presentNext() {
        guard visibleID == nil, let offer = offers.first, !offer.needsDetail else { return }
        approvals.publish(offer, on: self)
        visibleID = offer.id
        handler(.approval(offer))
    }

    private func dismiss(_ id: String, value: String = "") {
        offers.removeAll { $0.id == id }
        if visibleID == id {
            approvals.dismiss(id)
            visibleID = nil
            handler(.approvalSettled(id: id, value: value))
        }
        presentNext()
    }

    private func reply(_ id: UInt64, result: ManagementForm.Fields?) throws {
        if let key = details.removeValue(forKey: id) {
            guard let index = offers.firstIndex(where: { $0.id == key }) else { return }
            guard let result else { dismiss(key); return }
            guard result[":interaction-id"]?.string == offers[index].interaction,
                  result[":revision"]?.unsigned == offers[index].revision,
                  result[":start"]?.unsigned == 0, let text = result[":text"]?.string,
                  result[":end"]?.unsigned == UInt64(text.unicodeScalars.count) else {
                throw BridgeError.invalid("Invalid approval detail.")
            }
            if result[":next"]?.isNull == true, result[":end"] == result[":length"], text.utf8.count <= 16_384 {
                offers[index].entry = text
            } else {
                // Existing app versions display at most 16 KiB. Never allow
                // approval of a command or tool call the app would truncate.
                offers[index].entry = "This request is too long to review here. Review it in the terminal."
                offers[index].options.removeAll { $0.value != "deny" }
                guard !offers[index].options.isEmpty else { throw BridgeError.invalid("Approval exceeds the app display limit.") }
            }
            offers[index].needsDetail = false
            presentNext()
            return
        }
        lock.lock()
        let answer = answers.removeValue(forKey: id)
        lock.unlock()
        guard let answer else { throw BridgeError.invalid("Unexpected world reply.") }
        defer { answer.done.signal() }
        if let result {
            guard result[":interaction-id"]?.string == answer.approval.interaction,
                  result[":revision"]?.unsigned == answer.approval.revision,
                  result[":status"] == .atom(":accepted") else {
                throw BridgeError.invalid("Invalid approval receipt.")
            }
        }
        dismiss(answer.approval.id, value: result == nil ? "" : answer.value)
        answer.accepted = result != nil
    }

    /// Only the HTTP worker waits. The reader continues to deliver events
    /// while the world considers this exact answer.
    fileprivate func answer(_ approval: Approval, value: String, context: BackendRequestContext) throws -> Bool {
        let answer = Answer(approval, value)
        do {
            lock.lock(); defer { lock.unlock() }
            guard !stopped, let connection else { return false }
            try context.check()
            let id = try connection.interaction(id: approval.interaction, revision: approval.revision, value: value)
            answers[id] = answer
        } catch {
            stop()
            throw error
        }
        guard answer.done.wait(timeout: min(context.deadline, .now() + 10)) == .success,
              let accepted = answer.accepted else {
            stop()
            throw BridgeError.invalid("The answer could not be confirmed. Check the session before retrying.")
        }
        return accepted
    }
}
