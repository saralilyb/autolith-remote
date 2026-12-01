import Foundation

struct SessionStreamCursor: Equatable, Sendable {
    let epoch: String
    let sequence: Int
}

enum SessionStreamError: LocalizedError {
    case invalidEnvelope, sequenceGap, server(String)
    var errorDescription: String? {
        switch self {
        case .invalidEnvelope: "Invalid live activity message."
        case .sequenceGap: "Live activity lost its place. Requesting a snapshot."
        case .server(let message): message
        }
    }
}

/// Ephemeral activity is separate from the durable HTTP transcript.
struct SessionStream: Sendable {
    struct Envelope: Decodable {
        struct Payload: Decodable { var event: Event?; var status: Session?; var approval: SessionApproval? }
        let version: Int
        let type: String
        let sessionID: String
        var epoch: String?
        var sequence: Int?
        var status: Session?
        var activity: [Event]?
        var kind: String?
        var payload: Payload?
        var error: String?
        var transcriptRevision: String?
    }
    let sessionID: String
    private(set) var cursor: SessionStreamCursor?
    private(set) var activity: [Event] = []
    private(set) var status: Session?
    private(set) var transcriptChanged = false
    private(set) var statusChanged = false
    private(set) var activityChanged = false
    /// The assistant text streaming now. It stays after it ends until the transcript shows the durable message.
    private(set) var draft: Event?
    private(set) var draftEnded = false
    private(set) var draftChanged = false
    /// The approval the session waits on while this stream is connected.
    private(set) var approval: SessionApproval?
    private(set) var approvalChanged = false
    private var transcriptRevision: String?
    static let draftLimit = 262_144

    init(sessionID: String) {
        self.sessionID = sessionID
    }

    mutating func receive(_ data: Data) throws -> Bool {
        transcriptChanged = false
        statusChanged = false
        activityChanged = false
        draftChanged = false
        approvalChanged = false
        guard data.count <= 1_048_576 else { throw SessionStreamError.invalidEnvelope }
        let message = try JSONDecoder().decode(Envelope.self, from: data)
        guard message.version == 1, message.sessionID == sessionID else { throw SessionStreamError.invalidEnvelope }
        if message.type == "error" { throw SessionStreamError.server(message.error ?? "Stream rejected.") }
        guard let epoch = message.epoch, !epoch.isEmpty, let sequence = message.sequence, sequence >= 0,
              message.status == nil || message.status?.id == sessionID,
              message.payload?.status == nil || message.payload?.status?.id == sessionID else {
            throw SessionStreamError.invalidEnvelope
        }
        if message.type == "snapshot" {
            guard let status = message.status, let activity = message.activity else { throw SessionStreamError.invalidEnvelope }
            statusChanged = self.status != status
            // A new bridge stream is a new approving connection; it reports only approvals asked from now on.
            if cursor?.epoch != epoch, approval != nil { approval = nil; approvalChanged = true }
            self.status = status
            activityChanged = true
            self.activity = []
            for event in activity { upsert(event) }
            transcriptChanged = cursor?.epoch != epoch || message.transcriptRevision == nil
                || transcriptRevision != message.transcriptRevision
            transcriptRevision = message.transcriptRevision
        } else if message.type == "event" {
            guard let cursor, cursor.epoch == epoch else { return try resnapshot() }
            if sequence <= cursor.sequence { return false }
            guard cursor.sequence < Int.max, sequence == cursor.sequence + 1 else { return try resnapshot() }
            guard message.kind != nil else { throw SessionStreamError.invalidEnvelope }
            if let kind = message.kind, kind.hasPrefix("draft") {
                try receiveDraft(kind: kind, event: message.payload?.event)
            } else if let kind = message.kind, kind.hasPrefix("approval") {
                try receiveApproval(kind: kind, approval: message.payload?.approval)
            } else {
                if let status = message.payload?.status { self.status = status; statusChanged = true }
                if let event = message.payload?.event { upsert(event); activityChanged = true }
            }
            transcriptChanged = message.kind == "transcript-changed"
        } else { throw SessionStreamError.invalidEnvelope }
        cursor = SessionStreamCursor(epoch: epoch, sequence: sequence)
        return true
    }

    /// `draft` starts a row, `draft-append` extends the row of that id, `draft-end` marks it complete.
    private mutating func receiveDraft(kind: String, event: Event?) throws {
        guard let event else { throw SessionStreamError.invalidEnvelope }
        func bounded(_ text: String) -> String { String(decoding: text.utf8.prefix(Self.draftLimit), as: UTF8.self) }
        switch kind {
        case "draft":
            draft = Event(id: event.id, role: "assistant", tool: "", text: bounded(event.text), timestamp: event.timestamp)
            draftEnded = false
        case "draft-append":
            guard let current = draft, current.id == event.id, !draftEnded else { return }
            draft = Event(id: current.id, role: current.role, tool: "", text: bounded(current.text + event.text), timestamp: current.timestamp)
        case "draft-end":
            guard draft?.id == event.id, !draftEnded else { return }
            draftEnded = true
        default:
            return
        }
        draftChanged = true
    }

    /// `approval` asks; `approval-settled` says it was answered here, elsewhere, or dismissed.
    private mutating func receiveApproval(kind: String, approval received: SessionApproval?) throws {
        guard let received, !received.id.isEmpty else { throw SessionStreamError.invalidEnvelope }
        switch kind {
        case "approval":
            guard let options = received.options, !options.isEmpty, options.count <= 16 else { throw SessionStreamError.invalidEnvelope }
            func bounded(_ text: String?) -> String? { text.map { String(decoding: $0.utf8.prefix(16_384), as: UTF8.self) } }
            approval = SessionApproval(id: received.id, kind: received.kind, title: bounded(received.title),
                                       entry: bounded(received.entry), options: options)
        case "approval-settled":
            guard approval?.id == received.id else { return }
            approval = nil
        default:
            return
        }
        approvalChanged = true
    }

    /// Whether one of the transcript's latest assistant messages begins with DRAFT's text,
    /// so the durable message can replace the draft row.
    static func transcript(_ events: [Event], holds draft: Event) -> Bool {
        let opening = draft.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)
        guard !opening.isEmpty else { return true }
        return events.suffix(12).contains {
            $0.role == "assistant" && $0.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(opening)
        }
    }

    private mutating func resnapshot() throws -> Bool {
        cursor = nil
        activity = []
        throw SessionStreamError.sequenceGap
    }

    private mutating func upsert(_ event: Event) {
        let text = String(decoding: event.text.utf8.prefix(65_536), as: UTF8.self)
        let bounded = Event(id: event.id, role: event.role, tool: event.tool, text: text, timestamp: event.timestamp)
        activity.removeAll { $0.id == event.id }
        activity.append(bounded)
        while activity.count > 200 || activity.reduce(0, { $0 + $1.text.utf8.count + $1.id.utf8.count + $1.role.utf8.count + $1.tool.utf8.count }) > 1_048_576 {
            activity.removeFirst()
        }
    }
}
