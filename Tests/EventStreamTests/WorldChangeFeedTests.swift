import XCTest
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import AutolithBridge

final class WorldChangeFeedTests: XCTestCase {
    private let token = "D34A5282183CFF3F8A3F0F45F5B35342"

    private func record(pid: String? = "42", address: String = "127.0.0.1", port: String = "60170", token: String? = nil) throws -> ManagementForm {
        let pidField = pid.map { " :PID \($0)" } ?? ""
        let source = "(:LOCALGROUP-ENDPOINT :VERSION 1 :SESSION-ID \"world\"\(pidField) :ADDRESS \"\(address)\""
            + " :PORT \(port) :TOKEN \"\(token ?? self.token)\" :CREATED-AT 4004904349)"
        return try ManagementForm.parse(Data(source.utf8))
    }

    func testEndpointRecord() throws {
        let valid = try record()
        XCTAssertEqual(try DaemonConnection.endpoint(valid, processAlive: { $0 == 42 }),
                       DaemonConnection.Endpoint(port: 60170, token: token))
        XCTAssertThrowsError(try DaemonConnection.endpoint(valid, processAlive: { _ in false }))
        for invalid in [try record(address: "0.0.0.0"), try record(port: "70000"), try record(token: "short"),
                        try record(token: token + "-x"), try record(pid: nil)] {
            XCTAssertThrowsError(try DaemonConnection.endpoint(invalid, processAlive: { _ in true }))
        }
        // SBCL writes the token as a typed base string.
        let typed = try ManagementForm.parse(Data("(:LOCALGROUP-ENDPOINT :PID 42 :ADDRESS \"127.0.0.1\" :PORT 60966 :TOKEN #A((32) BASE-CHAR . \"\(token)\"))".utf8))
        XCTAssertEqual(try DaemonConnection.endpoint(typed, processAlive: { _ in true }).token, token)
    }

    func testChannelRecordNamesOnlyPlainIdentifiers() {
        let root = URL(fileURLWithPath: "/state/autolith")
        XCTAssertEqual(DaemonConnection.channelRecord(stateRoot: root, channel: "i5DFXHX")?.path,
                       "/state/autolith/world/endpoints/channels/i5DFXHX.sexp")
        for channel in ["", "../world", "a/b", "x.sexp", String(repeating: "a", count: 65)] {
            XCTAssertNil(DaemonConnection.channelRecord(stateRoot: root, channel: channel), channel)
        }
    }

    func testRequestFrame() {
        let frame = String(decoding: DaemonConnection.frame(WorldChangeFeed.request(token: token)), as: UTF8.self)
        let header = frame.prefix { $0 != "\n" }
        let payload = frame.dropFirst(header.count + 1)
        XCTAssertEqual(Int(header), payload.unicodeScalars.count)
        XCTAssertEqual(try ManagementForm.parse(Data(payload.utf8)),
                       .list([.atom(":world-terminal-request"), .atom(":version"), .atom("1"), .atom(":token"), .string(token),
                              .atom(":operation"), .atom(":watch-world"),
                              .atom(":arguments"), .list([.atom(":name"), .string("autolith-bridge"), .atom(":approves-p"), .atom("nil")])]))
        XCTAssertEqual(DaemonConnection.frame("(\"é🙂\")"), Data("6\n(\"é🙂\")".utf8))
    }

    func testTextEvents() {
        XCTAssertEqual(ChannelTextFollower.event("(:TEXT :DELTA \"Hello \\\"you\\\"\" :SEQUENCE 3 :RECORD-SEQUENCE 1)"), .delta("Hello \"you\""))
        XCTAssertEqual(ChannelTextFollower.event("(:TEXT :DELTA #A((2) BASE-CHAR . \"ok\") :SEQUENCE 4)"), .delta("ok"))
        XCTAssertEqual(ChannelTextFollower.event("(:RECORD :RECORD (:PROVIDER-ITEM :SEQ 9 :WIRE-JSON \"{}\") :SEQUENCE 5)"), .settled)
        XCTAssertEqual(ChannelTextFollower.event("(:WORK-FINISHED :KIND :SUBMIT :OUTCOME :DONE :IDLE-P T :SEQUENCE 6)"), .settled)
        XCTAssertNil(ChannelTextFollower.event("(:RECORD :RECORD (:CONTEXT-USAGE :SEQ 10) :SEQUENCE 7)"))
        XCTAssertNil(ChannelTextFollower.event("(:STATUS :STATUS :PROVIDER-PROGRESS :DETAILS NIL :SEQUENCE 8)"))
        XCTAssertNil(ChannelTextFollower.event("(:TEXT :DELTA #S(unreadable))"))
    }

    func testApprovalEvents() {
        let packet = "(:APPROVAL :ID \"a1\" :KIND :COMMAND :TITLE \"run ls\" :ENTRY \"Run ls in /tmp/\" :OPTIONS ((:VALUE \"once\" :DESCRIPTION \"allow this command once\") (:VALUE \"deny\" :DESCRIPTION NIL)) :SEQUENCE 3)"
        XCTAssertEqual(ChannelTextFollower.event(packet), .approval(.init(
            id: "a1", kind: "command", title: "run ls", entry: "Run ls in /tmp/",
            options: [.init(value: "once", description: "allow this command once"), .init(value: "deny", description: "")])))
        XCTAssertNil(ChannelTextFollower.event("(:APPROVAL :ID \"a1\" :KIND :COMMAND :OPTIONS NIL)"))
        XCTAssertEqual(ChannelTextFollower.event("(:APPROVAL-SETTLED :ID \"a1\" :VALUE \"once\" :SEQUENCE 4)"), .approvalSettled(id: "a1", value: "once"))
        XCTAssertEqual(ChannelTextFollower.event("(:APPROVAL-SETTLED :ID \"a1\" :VALUE NIL :SEQUENCE 4)"), .approvalSettled(id: "a1", value: ""))
        XCTAssertEqual(ChannelTextFollower.answerPacket(id: 1, approval: "a\"1", value: "once"),
                       "(:answer :id 1 :approval \"a\\\"1\" :value \"once\")")
    }

    func testAnswersOverItsOwnConnection() throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        server.serve { socket in
            let request = try server.receiveFrame(socket)
            XCTAssertTrue(request.contains(":operation :client") && request.contains(":approves-p nil"), request)
            try server.writeFrames(socket, ["(:ATTACHED :SESSION-ID \"s\")"])
            let answer = try server.receiveFrame(socket)
            XCTAssertEqual(answer, "(:answer :id 1 :approval \"a1\" :value \"once\")")
            try server.writeFrames(socket, ["(:TEXT :DELTA \"x\")", "(:APPROVAL-SETTLED :ID \"a1\" :VALUE \"once\")",
                                            "(:REPLY :ID 1 :OK T :ACCEPTED-P T)"])
        }
        XCTAssertTrue(try ChannelTextFollower.answer(endpoint: .init(port: server.port, token: token), approval: "a1", value: "once"))
    }

    func testFollowsChannelTextWithCharacterCountedFrames() throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        server.serve { socket in
            let request = try server.receiveFrame(socket)
            XCTAssertTrue(request.contains(":operation :client") && request.contains(":approves-p t"), request)
            let delta = "(:TEXT :DELTA \"Grüße 🙂\" :SEQUENCE 2)"
            let frame = Array("\(delta.unicodeScalars.count)\n\(delta)".utf8)
            try server.writeFrames(socket, ["(:ATTACHED :SESSION-ID \"s\")"])
            // Split inside the emoji's UTF-8 bytes.
            let split = frame.count - 2
            try server.write(socket, bytes: Array(frame[..<split]))
            try server.write(socket, bytes: Array(frame[split...]))
            try server.writeFrames(socket, ["(:RECORD :RECORD (:CONTEXT-USAGE :SEQ 1))", "(:RECORD :RECORD (:PROVIDER-ITEM :SEQ 2))"])
        }
        let lock = NSLock()
        var events: [ChannelTextFollower.Event] = []
        var done = false
        let follower = ChannelTextFollower(endpoint: .init(port: server.port, token: token), handler: { event in
            lock.lock(); events.append(event); lock.unlock()
        }, finished: { lock.lock(); done = true; lock.unlock() })
        try wait("the stream to end") { lock.lock(); defer { lock.unlock() }; return done }
        follower.stop()
        XCTAssertEqual(events, [.delta("Grüße 🙂"), .settled])
    }

    func testFollowsChangesUntilTheWorldCloses() throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        let release = DispatchSemaphore(value: 0)
        server.serve { socket in
            let request = try server.receiveFrame(socket)
            XCTAssertTrue(request.contains(":watch-world") && request.contains(self.token), request)
            // A frame split across writes and two frames in one write both arrive whole.
            try server.write(socket, "23\n(:ATTACHED :REV")
            try server.write(socket, "ISION 7)")
            try server.write(socket, "28\n(:WORLD-CHANGED :REVISION 8)28\n(:WORLD-CHANGED :REVISION 9)")
            _ = release.wait(timeout: .now() + 5)
        }
        let feed = WorldChangeFeed { WorldChangeFeed.Endpoint(port: server.port, token: self.token) }
        let notices = NSLock()
        var count = 0
        _ = feed.observe { notices.lock(); count += 1; notices.unlock() }
        feed.start()
        try wait("three generations") { feed.generation == 3 && feed.connected }
        notices.lock(); XCTAssertEqual(count, 3); notices.unlock()
        release.signal()
        try wait("disconnection") { !feed.connected }
        XCTAssertEqual(feed.generation, 3)
    }

    func testRefusalIsAnError() throws {
        let server = try LoopbackServer()
        defer { server.stop() }
        server.serve { socket in
            _ = try server.receiveFrame(socket)
            try server.write(socket, "34\n(:ERROR :MESSAGE \"Invalid token.\")")
        }
        let feed = WorldChangeFeed { WorldChangeFeed.Endpoint(port: server.port, token: self.token) }
        feed.start()
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertFalse(feed.connected)
        XCTAssertEqual(feed.generation, 0)
    }

    private func wait(_ what: String, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out waiting for \(what)"); return }
            Thread.sleep(forTimeInterval: 0.02)
        }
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
        var header = ""
        while true { let next = try byte(); if next == 10 { break }; header.append(Character(UnicodeScalar(next))) }
        guard let size = Int(header) else { throw NSError(domain: "frame", code: 1) }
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

    /// Writes PACKETS as daemon frames in one send, counting Unicode characters as SBCL does.
    func writeFrames(_ socket: Int32, _ packets: [String]) throws {
        try write(socket, packets.map { "\($0.unicodeScalars.count)\n\($0)" }.joined())
    }

    func stop() { close(listener) }
}
