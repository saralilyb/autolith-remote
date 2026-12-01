import XCTest
@testable import ClientCore

final class SessionStreamTests: XCTestCase {
    func testSnapshotRevisionSuppressesUnchangedHistoryButResyncsAfterReconnect() throws {
        var stream = SessionStream(sessionID: "s")
        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: message("snapshot")) as? [String: Any])
        body["transcriptRevision"] = "a"
        _ = try stream.receive(JSONSerialization.data(withJSONObject: body))
        XCTAssertTrue(stream.transcriptChanged)
        for sequence in 2...30 {
            body["sequence"] = sequence
            _ = try stream.receive(JSONSerialization.data(withJSONObject: body))
            XCTAssertFalse(stream.transcriptChanged)
        }
        body["transcriptRevision"] = "b"
        _ = try stream.receive(JSONSerialization.data(withJSONObject: body))
        XCTAssertTrue(stream.transcriptChanged)
        body["epoch"] = "reconnected"
        _ = try stream.receive(JSONSerialization.data(withJSONObject: body))
        XCTAssertTrue(stream.transcriptChanged)
        body.removeValue(forKey: "transcriptRevision")
        _ = try stream.receive(JSONSerialization.data(withJSONObject: body))
        XCTAssertTrue(stream.transcriptChanged)
    }
    func testDraftGrowsEndsAndStaysOutOfActivity() throws {
        var stream = SessionStream(sessionID: "s")
        _ = try stream.receive(message("snapshot", sequence: 1))
        func draft(_ kind: String, _ sequence: Int, id: String = "d1", text: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["version": 1, "type": "event", "sessionID": "s", "epoch": "a", "sequence": sequence,
                                                        "kind": kind, "payload": ["event": ["id": id, "role": "assistant", "tool": "", "text": text]]])
        }
        _ = try stream.receive(draft("draft", 2, text: "Hel"))
        _ = try stream.receive(draft("draft-append", 3, text: "lo ü"))
        XCTAssertTrue(stream.draftChanged)
        XCTAssertEqual(stream.draft?.text, "Hello ü")
        XCTAssertEqual(stream.draft?.role, "assistant")
        XCTAssertFalse(stream.activity.contains { $0.id == "d1" })
        // Another draft's pieces do not extend this one.
        _ = try stream.receive(draft("draft-append", 4, id: "other", text: "!"))
        XCTAssertFalse(stream.draftChanged)
        _ = try stream.receive(draft("draft-end", 5, text: ""))
        XCTAssertTrue(stream.draftEnded)
        XCTAssertEqual(stream.draft?.text, "Hello ü")
        // A snapshot keeps the draft; a new one replaces it.
        _ = try stream.receive(message("snapshot", sequence: 6))
        XCTAssertEqual(stream.draft?.id, "d1")
        _ = try stream.receive(draft("draft", 7, id: "d2", text: "Next"))
        XCTAssertEqual(stream.draft?.text, "Next")
        XCTAssertFalse(stream.draftEnded)
    }

    func testTranscriptHoldsDraft() {
        let draft = Event(id: "d", role: "assistant", tool: "", text: "  Short version: it works.\n\nMore")
        let held = [Event(id: "1", role: "user", tool: "", text: "hi"),
                    Event(id: "2", role: "assistant", tool: "", text: "Short version: it works.\n\nMore text and the rest")]
        XCTAssertTrue(SessionStream.transcript(held, holds: draft))
        XCTAssertFalse(SessionStream.transcript(Array(held.prefix(1)), holds: draft))
        XCTAssertFalse(SessionStream.transcript([Event(id: "3", role: "user", tool: "", text: "Short version: it works.")], holds: draft))
    }

    func testApprovalAppearsAndSettles() throws {
        var stream = SessionStream(sessionID: "s")
        _ = try stream.receive(message("snapshot", sequence: 1))
        func approval(_ kind: String, _ sequence: Int, _ fields: [String: Any]) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["version": 1, "type": "event", "sessionID": "s", "epoch": "a", "sequence": sequence,
                                                        "kind": kind, "payload": ["approval": fields]])
        }
        let options: [[String: Any]] = [["value": "auto", "description": "classify"], ["value": "once", "description": ""],
                                        ["value": "full", "description": ""], ["value": "deny", "description": ""]]
        _ = try stream.receive(approval("approval", 2, ["id": "a1", "kind": "command", "title": "run ls", "entry": "Run ls in /", "options": options]))
        XCTAssertTrue(stream.approvalChanged)
        let pending = try XCTUnwrap(stream.approval)
        XCTAssertEqual(pending.heading, "Run this command?")
        XCTAssertEqual(pending.primary?.value, "once")
        XCTAssertEqual(pending.refusal?.value, "deny")
        XCTAssertEqual(pending.others.map(\.value), ["auto", "full"])
        // A snapshot on the same stream keeps it; settling another approval does not clear it.
        _ = try stream.receive(message("snapshot", sequence: 3))
        _ = try stream.receive(approval("approval-settled", 4, ["id": "other", "value": "once"]))
        XCTAssertEqual(stream.approval?.id, "a1")
        _ = try stream.receive(approval("approval-settled", 5, ["id": "a1", "value": ""]))
        XCTAssertTrue(stream.approvalChanged)
        XCTAssertNil(stream.approval)
        XCTAssertThrowsError(try stream.receive(approval("approval", 6, ["id": "a2", "options": []])))
    }

    func testApprovalEndsWithItsStream() throws {
        var stream = SessionStream(sessionID: "s")
        _ = try stream.receive(message("snapshot", sequence: 1))
        _ = try stream.receive(JSONSerialization.data(withJSONObject: [
            "version": 1, "type": "event", "sessionID": "s", "epoch": "a", "sequence": 2, "kind": "approval",
            "payload": ["approval": ["id": "a1", "options": [["value": "deny"]]]]]))
        XCTAssertEqual(stream.approval?.primary, nil)
        _ = try stream.receive(message("snapshot", sequence: 1, epoch: "b"))
        XCTAssertNil(stream.approval)
    }

    private func message(_ type: String = "event", sequence: Int = 1, epoch: String = "a", id: String = "s", eventID: String = "e", text: String = "hello") throws -> Data {
        var body: [String: Any] = ["version": 1, "type": type, "sessionID": id, "epoch": epoch, "sequence": sequence]
        let event: [String: Any] = ["id": eventID, "role": "tool-progress", "tool": "rlm.infer", "text": text]
        if type == "snapshot" {
            body["status"] = ["id": id, "title": "Test", "state": "working", "workspace": "/", "model": "test", "permissions": "ask", "queued": 0, "jobs": 2]
            body["activity"] = [event]
        } else { body["kind"] = "tool-progress"; body["payload"] = ["event": event] }
        return try JSONSerialization.data(withJSONObject: body)
    }

    func testSnapshotReplacementReplayAndCumulativeText() throws {
        var stream = SessionStream(sessionID: "s")
        XCTAssertTrue(try stream.receive(message("snapshot", sequence: 4)))
        XCTAssertEqual(stream.status?.jobs, 2)
        XCTAssertTrue(try stream.receive(message(sequence: 5, text: "hello world")))
        XCTAssertEqual(stream.activity.map(\.text), ["hello world"])
        XCTAssertFalse(try stream.receive(message(sequence: 5, text: "duplicate")))
        XCTAssertEqual(stream.activity.map(\.text), ["hello world"])
        XCTAssertTrue(try stream.receive(message("snapshot", sequence: 0, epoch: "b", eventID: "new")))
        XCTAssertEqual(stream.activity.map(\.id), ["new"])
        XCTAssertEqual(stream.cursor, SessionStreamCursor(epoch: "b", sequence: 0))
    }

    func testGapAndEpochChangeRequireSnapshot() throws {
        for changedEpoch in [false, true] {
            var stream = SessionStream(sessionID: "s")
            _ = try stream.receive(message("snapshot"))
            XCTAssertThrowsError(try stream.receive(message(sequence: changedEpoch ? 2 : 3, epoch: changedEpoch ? "b" : "a")))
            XCTAssertNil(stream.cursor)
            XCTAssertTrue(stream.activity.isEmpty)
        }
    }

    func testRejectWrongSessionAndEventWithoutSnapshot() throws {
        var stream = SessionStream(sessionID: "s")
        XCTAssertThrowsError(try stream.receive(message("snapshot", id: "other")))
        XCTAssertNil(stream.cursor)
        XCTAssertThrowsError(try stream.receive(message()))
        XCTAssertThrowsError(try stream.receive(message("snapshot", sequence: -1)))
    }
    func testStatusAndTranscriptInvalidation() throws {
        var stream = SessionStream(sessionID: "s")
        _ = try stream.receive(message("snapshot", sequence: 0))
        let status = #"{"version":1,"type":"event","sessionID":"s","epoch":"a","sequence":1,"kind":"status","payload":{"status":{"id":"s","title":"Test","state":"idle","workspace":"/","model":"test","permissions":"ask","queued":0,"jobs":0}}}"#
        XCTAssertTrue(try stream.receive(Data(status.utf8)))
        XCTAssertEqual(stream.status?.jobs, 0)
        let invalidation = #"{"version":1,"type":"event","sessionID":"s","epoch":"a","sequence":2,"kind":"transcript-changed","payload":{}}"#
        XCTAssertTrue(try stream.receive(Data(invalidation.utf8)))
        XCTAssertEqual(stream.cursor?.sequence, 2)
        XCTAssertEqual(stream.activity.count, 1)
        let error = #"{"version":1,"type":"error","sessionID":"s","error":"Unavailable"}"#
        XCTAssertThrowsError(try stream.receive(Data(error.utf8)))
    }


    func testBoundActivityAndText() throws {
        var stream = SessionStream(sessionID: "s")
        _ = try stream.receive(message("snapshot", sequence: 0))
        for index in 1...220 { _ = try stream.receive(message(sequence: index, eventID: "e\(index)")) }
        XCTAssertEqual(stream.activity.count, 200)
        _ = try stream.receive(message(sequence: 221, eventID: "large", text: String(repeating: "x", count: 100_000)))
        XCTAssertEqual(stream.activity.last?.text.utf8.count, 65_536)
        for index in 222...245 { _ = try stream.receive(message(sequence: index, eventID: "e\(index)", text: String(repeating: "x", count: 65_536))) }
        XCTAssertLessThanOrEqual(stream.activity.reduce(0) { $0 + $1.text.utf8.count }, 1_048_576)
    }

    func testActivityDoesNotRepublishOldStatusAndKeepsUpdateOrder() throws {
        var stream = SessionStream(sessionID: "s")
        _ = try stream.receive(message("snapshot", sequence: 0, eventID: "start"))
        XCTAssertTrue(stream.statusChanged)
        _ = try stream.receive(message(sequence: 1, eventID: "completed"))
        XCTAssertFalse(stream.statusChanged)
        XCTAssertTrue(stream.activityChanged)
        _ = try stream.receive(message(sequence: 2, eventID: "start"))
        XCTAssertEqual(stream.activity.map(\.id), ["completed", "start"])
        XCTAssertFalse(try stream.receive(message(sequence: 2)))
        XCTAssertFalse(stream.activityChanged)
        XCTAssertFalse(stream.statusChanged)
    }
}
