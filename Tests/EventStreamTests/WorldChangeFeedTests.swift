import XCTest
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import AutolithBridge

private func event(_ topic: String, _ cursor: Int, _ data: String, channel: Bool = true) -> String {
    let route = channel ? " :channel-id \"c\"" : ""
    return "(:event :subscription-id \"1\" :epoch \"e\" :cursor \(cursor) :topic :\(topic)\(route) :data \(data))"
}

private func approval(_ revision: Int, detail: Bool = false) -> String {
    """
    (:id "a1" :revision \(revision) :kind :approval :title "run ls" :detail-available-p \(detail ? "t" : "nil")
     :content (:kind :command :entry "Run ls" :choices ((:id "once" :description "this time") (:id "deny")))
     :actions ((:id :choose) (:id :cancel)))
    """
}

private let seed = """
(:id (:volatile "scope" "g" 7 1) :kind :message
 :data (:role :assistant :active-p t :start 0 :end 2 :text "Hi"))
"""

private func hello(_ server: LoopbackServer, _ socket: Int32, channel: Bool = true) throws {
    let request = try server.receiveFrame(socket)
    let capabilities = channel ? "(:approvals)" : "nil"
    XCTAssertEqual(request, "(:hello :id 1 :versions (2) :capabilities \(capabilities))")
    try server.writeFrames(socket, ["""
        (:reply :id 1 :result (:version 2 :server-id "world" :capabilities \(capabilities)
         :operation-scope "op" :operation-counter 5 :extension (1.25d0 1/2)))
        """])
}

private func attach(_ server: LoopbackServer, _ socket: Int32, channel: Bool = true,
                    state: String = "(:interactions nil)", streams: String = "nil") throws {
    try hello(server, socket, channel: channel)
    let request = try server.receiveFrame(socket)
    let packet = try ManagementForm.parse(Data(request.utf8), world: true)
    let fields = try packet.record(packet: true)
    XCTAssertEqual(packet.list?.first, .atom(":subscribe"))
    XCTAssertEqual(fields[":id"], .atom("2"))
    XCTAssertEqual(fields[":subscription-id"], .string("1"))
    if channel {
        XCTAssertEqual(fields[":channel-id"], .string("c"))
        XCTAssertEqual(fields[":approves-p"], .atom("t"))
        XCTAssertEqual(fields[":topics"]?.list, [":transcript", ":work-finished", ":interaction-opened",
                                                 ":interaction-updated", ":interaction-settled"].map(ManagementForm.atom))
    } else {
        XCTAssertNil(fields[":channel-id"])
        XCTAssertNil(fields[":approves-p"])
        XCTAssertEqual(fields[":topics"]?.list, [.atom(":world-changed")])
    }
    let snapshot = channel ? "(:state \(state) :streams \(streams))" : "(:revision 7)"
    try server.writeFrames(socket, [
        "(:reply :id 2 :result (:status :fresh :cursor 0 :epoch \"e\" :snapshot \(snapshot)))",
        event("subscription-ready", 0, "nil", channel: channel)
    ])
}

final class WorldChangeFeedTests: XCTestCase {
    func testNativeFramesAndRecordValidation() throws {
        XCTAssertEqual(DaemonConnection.frame("(λ)"), Data([0, 0, 0, 4, 40, 0xce, 0xbb, 41]))
        let text = "\u{301}x\"\u{301}\\\n"
        let packet = "(:EVENT :a \(ManagementForm.quote(text)) :b (1.2e-3 42/7 :future-key))"
        let parsed = try ManagementForm.parse(Data(packet.utf8), world: true)
        XCTAssertEqual(try parsed.record(packet: true)[":a"]?.string, text)
        for source in ["(:event :id 1 :ID 2)", "(:event :x)", "(:event x 1)", "(:event :x #.(read))",
                       "(:event :x #A((1) BASE-CHAR . \"x\"))", "(:event :x 1/0)"] {
            XCTAssertThrowsError(try ManagementForm.parse(Data(source.utf8), world: true).record(packet: true), source)
        }
        XCTAssertThrowsError(try ManagementForm.parse(Data("(:x 1/2)".utf8)))
    }

    func testFollowsWorldOnlyAfterSubscriptionReadyAndFallsBackWhenClosed() throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        server.serve { socket in
            try attach(server, socket, channel: false)
            try server.writeFrames(socket, [
                event("world-changed", 1, "(:domains (:history))", channel: false),
                event("unknown-topic", 2, "nil", channel: false),
                event("world-changed", 3, "(:domains (:catalogue))", channel: false),
                event("subscription-closed", 3, "(:reason :resync-required)", channel: false)
            ])
        }
        let feed = WorldChangeFeed { server.endpoint }
        var seen: [Bool] = []
        _ = feed.observe { seen.append(feed.connected) }
        XCTAssertThrowsError(try feed.follow { XCTAssertEqual(feed.connectedEndpoint, server.endpoint) })
        XCTAssertEqual(seen, [true, true, true, false])
        XCTAssertEqual(feed.generation, 3)
        XCTAssertNil(feed.connectedEndpoint)
    }

    func testRefusesMismatchedWorldMissingCapabilityOrBadFraming() throws {
        func response(id: String, capabilities: String) -> [UInt8] {
            let hello = "(:version 2 :server-id \"\(id)\" :operation-scope \"s\" :operation-counter 0 :capabilities \(capabilities))"
            return Array(DaemonConnection.frame("(:reply :id 1 :result \(hello))"))
        }
        let replies: [[UInt8]] = [
            [0, 0, 0, 0], [2, 0, 0, 1], [0, 0, 0, 1, 255], [0, 0, 0, 2, 40],
            response(id: "other", capabilities: "(:approvals)"),
            response(id: "world", capabilities: "nil")
        ]
        for bytes in replies {
            let server = try LoopbackServer()
            defer { server.stop() }
            let done = expectation(description: "no subscription after a failed handshake")
            server.serve { socket in
                defer { done.fulfill() }
                _ = try server.receiveFrame(socket)
                try server.write(socket, bytes: bytes)
                _ = shutdown(socket, Int32(SHUT_WR))
                var first: UInt8 = 0
                let received = recv(socket, &first, 1, 0)
                XCTAssertEqual(received, 0, "Unexpected subscription data or socket error \(errno)")
            }
            XCTAssertThrowsError(try DaemonConnection(server.endpoint).subscribe(channel: "c"))
            wait(for: [done], timeout: 4)
        }
    }

    func testRejectsEventsFromOtherChannelsEpochsOrSubscriptions() throws {
        let valid = event("work-finished", 1, "nil")
        for wrong in [event("work-finished", 0, "nil"), valid.replacingOccurrences(of: "\"c\"", with: "\"other\""),
                      valid.replacingOccurrences(of: "\"e\"", with: "\"other\""),
                      valid.replacingOccurrences(of: "\"1\"", with: "\"2\"")] {
            let server = try LoopbackServer()
            defer { server.stop() }
            server.serve { socket in
                try attach(server, socket)
                try server.writeFrames(socket, [wrong])
            }
            let connection = try DaemonConnection(server.endpoint)
            _ = try connection.subscribe(channel: "c")
            XCTAssertThrowsError(try connection.next())
        }
    }

    func testStreamsOnlyAssistantTextFromInitialSnapshotThroughPartialReplacement() throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        server.serve { socket in
            try attach(server, socket, streams: "(\(seed))")
            let id = "(:volatile \"scope\" \"g\" 7 1)"
            let delta = event("transcript", 1, "(:op :append :id \(id) :offset 2 :text \"🙂\" :retain-from 0)")
            let frame = Array(DaemonConnection.frame(delta))
            // Split the header and then the emoji's UTF-8 bytes.
            let split = try XCTUnwrap(frame.firstIndex(of: 0xf0)) + 2
            try server.write(socket, bytes: Array(frame[..<2]))
            try server.write(socket, bytes: Array(frame[2..<split]))
            try server.write(socket, bytes: Array(frame[split...]))
            try server.writeFrames(socket, [
                event("transcript", 2, "(:op :insert :records ((:id (2) :kind :thought :data (:active-p t :text \"hidden\"))))"),
                event("transcript", 3, "(:op :append :id (2) :offset 6 :text \"hidden\")"),
                event("transcript", 4, "(:op :replace :remove-ids (\(id)) :streams ((:id \(id) :more-p t)))"),
                event("transcript", 5, "(:op :append :id \(id) :offset 3 :text \"!\")"),
                event("transcript", 6, "(:op :replace :remove-ids (\(id)) :streams ((:id \(id) :more-p nil)))"),
                event("transcript", 7, "(:op :insert :records (\(seed)))"),
                event("work-finished", 8, "(:outcome :done)")
            ])
        }
        let ended = expectation(description: "stream ended")
        var events = [ChannelTextFollower.Event]()
        let follower = ChannelTextFollower(endpoint: server.endpoint, channel: "c", approvals: ApprovalRoutes(),
                                           handler: { events.append($0) }, finished: { ended.fulfill() })
        defer { follower.stop() }
        wait(for: [ended], timeout: 4)
        XCTAssertEqual(events, [.delta("Hi"), .delta("🙂"), .delta("!"), .settled, .delta("Hi"), .settled])
    }

    func testDraftRejectsUnknownOffsetsAndOverflow() throws {
        var draft = ChannelTextFollower.Draft()
        func form(_ packet: String) throws -> ManagementForm { try ManagementForm.parse(Data(packet.utf8), world: true) }
        try draft.insert(form("(\(seed))")) { _ in }
        let missed = "(:op :append :id (:volatile \"scope\" \"g\" 7 1) :offset 4 :text \"lost\")"
        XCTAssertThrowsError(try draft.apply(form(missed)) { _ in })
        let invalid = seed.replacingOccurrences(of: ":start 0", with: ":start \(UInt64.max)")
        XCTAssertThrowsError(try draft.insert(form("(\(invalid))")) { _ in })
    }

    func testLostAnswerReceiptDoesNotRetryOrLeaveAnApprovalRoute() throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        server.serve { socket in
            try attach(server, socket)
            try server.writeFrames(socket, [event("interaction-opened", 1, approval(1))])
            let request = try server.receiveFrame(socket)
            XCTAssertTrue(request.hasPrefix("(:answer-interaction"))
            // Connection closes before the world reports the outcome.
        }
        let seen = expectation(description: "approval")
        let ended = expectation(description: "connection closed")
        let routes = ApprovalRoutes()
        var key = ""
        let follower = ChannelTextFollower(endpoint: server.endpoint, channel: "c", approvals: routes, handler: {
            if case .approval(let offer) = $0 { key = offer.id; seen.fulfill() }
        }, finished: { ended.fulfill() })
        defer { follower.stop() }
        wait(for: [seen], timeout: 4)
        XCTAssertThrowsError(try routes.answer(channel: "c", id: key, value: "once", context: BackendRequestContext()))
        wait(for: [ended], timeout: 4)
        XCTAssertFalse(try routes.answer(channel: "c", id: key, value: "once", context: BackendRequestContext()))
        var descriptor = pollfd(fd: server.listener, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&descriptor, 1, 100), 0)
    }

    func testAnswersExactRevisionOnOriginalSubscriptionAndHonorsEarlierSettlement() throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        let revise = DispatchSemaphore(value: 0)
        server.serve { socket in
            try attach(server, socket, state: "(:interactions (\(approval(1))))")
            XCTAssertEqual(revise.wait(timeout: .now() + 4), .success)
            try server.writeFrames(socket, [
                event("interaction-updated", 1, approval(2, detail: true)),
                event("interaction-settled", 2, "(:id \"a1\" :revision 1 :status :accepted)")
            ])
            let detail = try server.receiveFrame(socket)
            XCTAssertTrue(detail.hasPrefix("(:interaction-detail :id 3"))
            XCTAssertTrue(detail.contains(":revision 2 :limit 16384 :entry-only-p t"))
            try server.writeFrames(socket, [
                "(:reply :id 3 :result (:interaction-id \"a1\" :revision 2 :length 14 :start 0 :end 14 :text \"Run ls in /tmp\" :next nil))"
            ])
            let answer = try server.receiveFrame(socket)
            XCTAssertEqual(answer, "(:answer-interaction :id 4 :channel-id \"c\" :subscription-id \"1\" :interaction-id \"a1\" :revision 2 :operation-id \"op:6\" :action :choose :value \"once\")")
            try server.writeFrames(socket, [
                event("interaction-settled", 3, "(:id \"a1\" :revision 2 :status :accepted)"),
                "(:reply :id 4 :result (:interaction-id \"a1\" :revision 2 :status :accepted))"
            ])
        }
        let first = expectation(description: "pending snapshot approval")
        let second = expectation(description: "updated approval")
        let finished = expectation(description: "channel closed")
        let routes = ApprovalRoutes()
        var prior = "", latest = ""
        var settlements: [String] = []
        let follower = ChannelTextFollower(endpoint: server.endpoint, channel: "c", approvals: routes, handler: { event in
            switch event {
            case .approval(let offer) where offer.revision == 1:
                prior = offer.id
                first.fulfill()
            case .approval(let offer):
                XCTAssertEqual(offer.entry, "Run ls in /tmp")
                XCTAssertEqual(offer.options.map(\.value), ["once", "deny"])
                latest = offer.id
                second.fulfill()
            case .approvalSettled(_, let value):
                settlements.append(value)
            default:
                XCTFail("Unexpected event")
            }
        }, finished: { finished.fulfill() })
        defer { follower.stop() }
        wait(for: [first], timeout: 4)
        revise.signal()
        wait(for: [second], timeout: 4)
        XCTAssertNotEqual(prior, latest)
        let context = BackendRequestContext()
        XCTAssertFalse(try routes.answer(channel: "c", id: prior, value: "once", context: context))
        XCTAssertFalse(try routes.answer(channel: "another", id: latest, value: "once", context: context))
        XCTAssertFalse(try routes.answer(channel: "c", id: latest, value: "full", context: context))
        XCTAssertTrue(try routes.answer(channel: "c", id: latest, value: "once", context: context))
        XCTAssertFalse(try routes.answer(channel: "c", id: latest, value: "once", context: context))
        wait(for: [finished], timeout: 4)
        XCTAssertEqual(settlements, ["", "once"])
    }

    func testTruncatedRequestsCanOnlyBeRefusedAndACompetingAnswerWins() throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        server.serve { socket in
            try attach(server, socket)
            try server.writeFrames(socket, [event("interaction-opened", 1, approval(1, detail: true))])
            _ = try server.receiveFrame(socket)
            try server.writeFrames(socket, [
                "(:reply :id 3 :result (:interaction-id \"a1\" :revision 1 :length 99999 :start 0 :end 3 :text \"Run\" :next 3))"
            ])
            let answer = try server.receiveFrame(socket)
            XCTAssertTrue(answer.contains(":value \"deny\""))
            try server.writeFrames(socket, ["(:reply :id 4 :error (:code :conflict :message \"stale\"))"])
        }
        let seen = expectation(description: "review limit")
        let ended = expectation(description: "connection closed")
        let routes = ApprovalRoutes()
        var key = ""
        let follower = ChannelTextFollower(endpoint: server.endpoint, channel: "c", approvals: routes, handler: {
            if case .approval(let offer) = $0 {
                XCTAssertEqual(offer.options.map(\.value), ["deny"])
                key = offer.id
                seen.fulfill()
            }
        }, finished: { ended.fulfill() })
        defer { follower.stop() }
        wait(for: [seen], timeout: 4)
        XCTAssertFalse(try routes.answer(channel: "c", id: key, value: "once", context: BackendRequestContext()))
        XCTAssertFalse(try routes.answer(channel: "c", id: key, value: "deny", context: BackendRequestContext()))
        wait(for: [ended], timeout: 4)
    }
}

/// One-connection TCP listener on 127.0.0.1 speaking daemon frames.
private final class LoopbackServer {
    let listener: Int32
    let port: UInt16

    init() throws {
        #if canImport(Darwin)
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #else
        let listener = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard listener >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, size) == 0 && listen(listener, 4) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        guard bound else { close(listener); throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        self.listener = listener
        port = UInt16(bigEndian: address.sin_port)
    }

    func serve(_ handler: @escaping (Int32) throws -> Void) {
        DispatchQueue.global().async {
            let socket = accept(self.listener, nil, nil)
            guard socket >= 0 else { return }
            defer { close(socket) }
            var timeout = timeval(); timeout.tv_sec = 3
            setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            do { try handler(socket) } catch { XCTFail("Fixture failed: \(error)") }
        }
    }

    func receiveFrame(_ socket: Int32) throws -> String {
        func byte() throws -> UInt8 {
            var value: UInt8 = 0
            guard recv(socket, &value, 1, 0) == 1 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            return value
        }
        let size = try (0..<4).reduce(0) { count, _ in (count << 8) | Int(try byte()) }
        guard (1...65_536).contains(size) else { throw NSError(domain: "frame", code: 1) }
        return String(decoding: try (0..<size).map { _ in try byte() }, as: UTF8.self)
    }

    func write(_ socket: Int32, _ text: String) throws {
        try write(socket, bytes: Array(text.utf8))
    }

    func write(_ socket: Int32, bytes: [UInt8]) throws {
        #if canImport(Darwin)
        let written = Darwin.send(socket, bytes, bytes.count, 0)
        #else
        let written = Glibc.send(socket, bytes, bytes.count, Int32(MSG_NOSIGNAL))
        #endif
        guard written == bytes.count else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    /// Encode frames independently of the client under test.
    func writeFrames(_ socket: Int32, _ packets: [String]) throws {
        var bytes = [UInt8]()
        for packet in packets {
            let count = packet.utf8.count
            bytes += [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: count >> $0) }
            bytes += packet.utf8
        }
        try write(socket, bytes: bytes)
    }

    var endpoint: DaemonConnection.Endpoint { .init(port: port, serverID: "world") }

    func stop() { close(listener) }
}
