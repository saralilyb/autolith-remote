import Foundation
import BridgeCore
import CoreFoundation

/// A single authenticated subscription. All mutable state belongs to the listener queue.
final class EventStream {
    private let connection: BridgeConnection
    private let queue: DispatchQueue
    private let backend: BackendPool
    private let onClose: () -> Void
    private let receiptRevision: () -> String
    private var decoder = WebSocketDecoder(maximumMessageBytes: 8192)
    private var pollTimer: DispatchSourceTimer?
    private var pollInFlight = false
    private var timer: DispatchSourceTimer?
    private var subscribed = false
    private var closed = false
    private var closing = false
    private var pendingBytes = 0
    private var receivedEnvelope = false
    private var lastPong = DispatchTime.now().uptimeNanoseconds
    private var sessionID = ""
    private var epoch = ""
    private var sequence = 0
    private let changes: WorldChangeFeed?
    private var changeObserver: UUID?
    /// The feed generation and outbox revision the last snapshot started from; nil before the first.
    private var seenGeneration: UInt64?
    private var seenReceipt = ""
    private var lastPoll: UInt64 = 0
    private var recheckScheduled = false
    private var lastSnapshot: Data?
    private let approvals: ApprovalRoutes?
    private var channelRunning = false
    private var follower: ChannelTextFollower?
    private var lastFollowAttempt: UInt64?
    /// The assistant text streaming now, sent to the app as a draft row until it is a durable record.
    private var draftID: String?
    private var draftAnnounced = false
    private var draftBytes = 0
    private var draftCount = 0
    private var pendingDraft = ""
    private var draftFlushScheduled = false
    /// The approval the channel waits on, as last sent to the app.
    private var pendingApproval: String?

    init(connection: BridgeConnection, queue: DispatchQueue, backend: BackendPool, changes: WorldChangeFeed? = nil,
         approvals: ApprovalRoutes? = nil,
         receiptRevision: @escaping () -> String = { "" }, onClose: @escaping () -> Void) {
        self.connection = connection; self.queue = queue; self.backend = backend; self.onClose = onClose
        self.changes = changes
        self.approvals = approvals
        self.receiptRevision = receiptRevision
    }

    func start(response: Data, remainder: Data) {
        send(response)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self, !self.closing else { return }
            if DispatchTime.now().uptimeNanoseconds - self.lastPong > 45_000_000_000 {
                self.stop(); return
            }
            self.send(try! WebSocketEncoder.ping(Data("autolith".utf8)))
        }
        self.timer = timer; timer.resume()
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, !self.subscribed else { return }
            self.fail("Subscribe within 10 seconds.")
        }
        if !remainder.isEmpty { consume(remainder) }
        receive()
    }

    private func receive() {
        guard !closing else { return }
        connection.receive { [self] data, ended, error in
            guard !closing else { return }
            if let data { consume(data) }
            if ended || error != nil { stop() } else { receive() }
        }
    }

    private func consume(_ data: Data) {
        do {
            for event in try decoder.receive(data) {
                guard !closing else { return }
                switch event {
                case .text(let text):
                    guard !subscribed else { fail("One subscription is allowed per connection."); return }
                    try subscribe(text)
                case .ping(let payload): send(try WebSocketEncoder.pong(payload))
                case .pong(let payload):
                    if payload == Data("autolith".utf8) { lastPong = DispatchTime.now().uptimeNanoseconds }
                case .close(let code, let reason): finish(code: code ?? 1000, reason: reason)
                }
            }
        } catch { fail("Invalid event stream request.") }
    }

    static func subscription(_ text: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              object["operation"] as? String == "subscribe",
              let id = object["id"] as? String, !id.isEmpty, id.utf8.count <= 1024 else {
            throw BridgeError.invalid("Invalid subscription")
        }
        if let epoch = object["epoch"], !(epoch is String) { throw BridgeError.invalid("Invalid epoch") }
        if let after = object["after"] {
            guard let number = after as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue >= 0, number.doubleValue <= 9_007_199_254_740_991,
                  number.doubleValue.rounded(.down) == number.doubleValue else { throw BridgeError.invalid("Invalid cursor") }
        }
        return object
    }

    private func subscribe(_ text: String) throws {
        let object = try Self.subscription(text)
        sessionID = object["id"] as! String
        epoch = object["epoch"] as? String ?? ""
        subscribed = true
        epoch = UUID().uuidString
        if let changes {
            changeObserver = changes.observe { [weak self] in
                self?.queue.async { [weak self] in self?.pollIfNeeded() }
            }
        }
        let pollTimer = DispatchSource.makeTimerSource(queue: queue)
        pollTimer.schedule(deadline: .now(), repeating: 1)
        pollTimer.setEventHandler { [weak self] in self?.pollIfNeeded() }
        self.pollTimer = pollTimer
        pollTimer.resume()
    }

    /// Snapshots start at most once per interval, however often the world changes.
    static let minimumPollInterval: TimeInterval = 1
    /// Without the world change feed, the stream polls on this interval.
    static let fallbackPollInterval: TimeInterval = 2
    /// With the feed, a slow refresh covers anything it does not announce.
    static let refreshInterval: TimeInterval = 30

    /// Starts a snapshot when the world or the outbox changed, or when the interval for the
    /// feed's state has elapsed.
    private func pollIfNeeded() {
        guard !closing, subscribed else { return }
        followIfNeeded()
        guard !pollInFlight else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = seenGeneration == nil ? TimeInterval.infinity : TimeInterval(now - lastPoll) / 1e9
        let generation = changes?.generation ?? 0
        let receipt = receiptRevision()
        let live = changes?.connected == true
        let due = seenGeneration == nil || receipt != seenReceipt
            || (live && generation != seenGeneration)
            || elapsed >= (live ? Self.refreshInterval : Self.fallbackPollInterval)
        guard due else { return }
        guard elapsed >= Self.minimumPollInterval else {
            if !recheckScheduled {
                recheckScheduled = true
                queue.asyncAfter(deadline: .now() + (Self.minimumPollInterval - elapsed)) { [weak self] in
                    self?.recheckScheduled = false
                    self?.pollIfNeeded()
                }
            }
            return
        }
        seenGeneration = generation
        seenReceipt = receipt
        lastPoll = now
        poll()
    }

    private var pollContext: BackendRequestContext?
    private func poll() {
        guard !closing, !pollInFlight else { return }
        pollInFlight = true
        let context = BackendRequestContext()
        pollContext = context
        let id = sessionID
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            let result: Result<[String: Any], Error> = Result {
                var snapshot = try self.backend.watchSnapshot(id, context: context)
                snapshot["transcriptRevision"] = (snapshot["transcriptRevision"] as? String ?? "") + ":" + self.receiptRevision()
                return snapshot
            }
            self.queue.async {
                self.pollInFlight = false
                self.pollContext = nil
                guard !self.closing else { return }
                switch result {
                case .success(let snapshot):
                    // The app needs a snapshot only when it differs from the last one.
                    let state = try? JSONSerialization.data(withJSONObject: ["status": snapshot["status"]!, "transcriptRevision": snapshot["transcriptRevision"]!],
                                                            options: .sortedKeys)
                    if state == nil || state != self.lastSnapshot {
                        self.lastSnapshot = state
                        let envelope: [String: Any] = ["version": 1, "type": "snapshot", "sessionID": id,
                            "epoch": self.epoch, "sequence": self.sequence + 1, "status": snapshot["status"]!, "activity": [],
                            "transcriptRevision": snapshot["transcriptRevision"]!]
                        do { self.consumeLine(try JSONSerialization.data(withJSONObject: envelope)) }
                        catch { self.fail("Could not encode session status."); return }
                    }
                    self.pollIfNeeded()
                case .failure(let error): self.fail(error.localizedDescription)
                }
            }
        }
    }

    private func consumeLine(_ line: Data) {
        guard !closing else { return }
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            fail("Invalid backend stream output.")
            return
        }
        guard let version = object["version"] as? NSNumber,
              CFGetTypeID(version) != CFBooleanGetTypeID(), version == 1,
              let type = object["type"] as? String, ["snapshot", "event", "error"].contains(type),
              let text = String(data: line, encoding: .utf8) else {
            if let error = object["error"] as? String { fail(error) }
            else { fail("Unsupported backend event envelope.") }
            return
        }
        guard object["sessionID"] as? String == sessionID else { fail("Backend event belongs to another session."); return }
        if type != "error" {
            guard let nextEpoch = object["epoch"] as? String, !nextEpoch.isEmpty, nextEpoch.utf8.count <= 256,
                  let number = object["sequence"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let nextSequence = Int(number.stringValue), nextSequence >= 0 else {
                fail("Invalid backend event cursor."); return
            }
            if type == "event" {
                guard receivedEnvelope, nextEpoch == epoch, sequence < Int.max, nextSequence == sequence + 1,
                      object["kind"] is String, object["payload"] is [String: Any] else {
                    fail("Backend event sequence is out of order."); return
                }
            } else {
                guard let status = object["status"] as? [String: Any], status["id"] as? String == sessionID,
                      object["activity"] is [[String: Any]] else { fail("Invalid backend snapshot."); return }
                channelRunning = status["state"] as? String != "stopped"
                if !channelRunning { follower?.stop() }
            }
            epoch = nextEpoch
            sequence = nextSequence
        }
        receivedEnvelope = true
        send(WebSocketEncoder.text(text))
        if type == "error" { finish(code: 1011, reason: "Backend stream error") }
    }

    private func send(_ data: Data) {
        guard !closed else { return }
        guard pendingBytes + data.count <= 2_097_152 else { stop(); return }
        pendingBytes += data.count
        connection.send(data) { [self] error in
            pendingBytes -= data.count
            if error != nil || (closing && pendingBytes == 0) { stop() }
        }
    }

    private func fail(_ message: String) {
        guard !closing else { return }
        let object: [String: Any] = ["version": 1, "type": "error", "sessionID": sessionID,
                                     "epoch": epoch, "sequence": sequence, "error": String(message.prefix(4096))]
        if let data = try? JSONSerialization.data(withJSONObject: object), let text = String(data: data, encoding: .utf8) {
            send(WebSocketEncoder.text(text))
        }
        finish(code: 1011, reason: "Event stream failed")
    }

    private func finish(code: UInt16, reason: String) {
        guard !closing else { return }
        closing = true
        stopPolling()
        timer?.cancel(); timer = nil
        if let frame = try? WebSocketEncoder.close(code: code, reason: reason) { send(frame) }
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.stop() }
    }

    private func stopPolling() {
        pollTimer?.cancel(); pollTimer = nil
        pollContext?.cancel(); pollContext = nil
        if let changeObserver { changes?.removeObserver(changeObserver); self.changeObserver = nil }
        follower?.stop(); follower = nil
    }

    // MARK: Streamed text

    /// Draft text is sent at most this often, appended to what the app already has.
    static let draftInterval: TimeInterval = 0.1
    /// A longer answer stops growing in the draft; the transcript still carries all of it.
    static let draftLimit = 262_144
    /// A channel that is not running, or that dropped the stream, is tried again after this.
    static let followRetryInterval: TimeInterval = 5

    /// Attaches once the app has its first snapshot, so every approval asked from then on reaches it.
    private func followIfNeeded() {
        guard follower == nil, receivedEnvelope, channelRunning, let approvals, let endpoint = changes?.connectedEndpoint else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if let lastFollowAttempt, TimeInterval(now - lastFollowAttempt) / 1e9 < Self.followRetryInterval { return }
        lastFollowAttempt = now
        follower = ChannelTextFollower(endpoint: endpoint, channel: sessionID, approvals: approvals, handler: { [weak self] event in
            self?.queue.async { [weak self] in self?.receiveText(event) }
        }, finished: { [weak self] in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.follower = nil
                self.settleDraft()
                // Without this connection the channel stops waiting on the app's answer.
                if let id = self.pendingApproval { self.receiveText(.approvalSettled(id: id, value: "")) }
            }
        })
    }

    private func receiveText(_ event: ChannelTextFollower.Event) {
        guard !closing else { return }
        switch event {
        case .delta(let text):
            if draftID == nil {
                draftCount += 1
                draftID = "draft-\(epoch)-\(draftCount)"
                draftAnnounced = false
                draftBytes = 0
            }
            guard draftBytes < Self.draftLimit else { return }
            let remaining = Self.draftLimit - draftBytes
            if text.utf8.count <= remaining {
                pendingDraft += text
                draftBytes += text.utf8.count
            } else {
                var bytes = text.utf8.prefix(remaining)
                while String(bytes: bytes, encoding: .utf8) == nil { bytes = bytes.dropLast() }
                pendingDraft += String(decoding: bytes, as: UTF8.self)
                draftBytes = Self.draftLimit
            }
            if !draftFlushScheduled {
                draftFlushScheduled = true
                queue.asyncAfter(deadline: .now() + Self.draftInterval) { [weak self] in
                    self?.draftFlushScheduled = false
                    self?.flushDraft()
                }
            }
        case .settled:
            settleDraft()
        case .approval(let approval):
            pendingApproval = approval.id
            let options = approval.options.map { ["value": $0.value, "description": $0.description] }
            sendEvent(kind: "approval", payload: ["approval": ["id": approval.id, "kind": approval.kind, "title": approval.title,
                                                               "entry": approval.entry, "options": options]])
        case .approvalSettled(let id, let value):
            if pendingApproval == id { pendingApproval = nil }
            sendEvent(kind: "approval-settled", payload: ["approval": ["id": id, "value": value]])
        }
    }

    /// The first piece of a draft replaces any row of that id; later pieces append to it.
    private func flushDraft() {
        guard !closing, receivedEnvelope, let draftID, !pendingDraft.isEmpty else { return }
        sendDraft(kind: draftAnnounced ? "draft-append" : "draft", id: draftID, text: pendingDraft)
        draftAnnounced = true
        pendingDraft = ""
    }

    /// The app keeps a settled draft until its transcript holds the durable message.
    private func settleDraft() {
        flushDraft()
        if let draftID, draftAnnounced, !closing { sendDraft(kind: "draft-end", id: draftID, text: "") }
        draftID = nil
        draftAnnounced = false
        pendingDraft = ""
    }

    private func sendDraft(kind: String, id: String, text: String) {
        sendEvent(kind: kind, payload: ["event": ["id": id, "role": "assistant", "tool": "", "text": text]])
    }

    private func sendEvent(kind: String, payload: [String: Any]) {
        guard !closing, receivedEnvelope else { return }
        let envelope: [String: Any] = ["version": 1, "type": "event", "sessionID": sessionID, "epoch": epoch,
                                       "sequence": sequence + 1, "kind": kind, "payload": payload]
        do { consumeLine(try JSONSerialization.data(withJSONObject: envelope)) }
        catch { fail("Could not encode a live event.") }
    }

    func stop() {
        guard !closed else { return }
        closed = true; closing = true
        timer?.cancel(); timer = nil
        stopPolling()
        connection.cancel()
        onClose()
    }
}
