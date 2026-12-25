import XCTest
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import AutolithBridge

final class BackendPoolTests: XCTestCase {
    func testNativeEndpointMustComeFromTheAuthenticatedLoopbackWorld() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let complete = expectation(description: "identity replies")
        let valid: [String: Any] = ["host": "127.0.0.1", "id": "world", "port": 51478]
        let invalid: [[String: Any]] = [
            ["host": "0.0.0.0"], ["id": ""], ["port": 0], ["port": 65536],
            ["port": true], ["port": 1.5], ["port": "8080"]
        ]
        server.serve { socket in
            defer { complete.fulfill() }
            try server.authenticate(socket)
            for fields in [[:]] + invalid {
                let request = try ManagementTestServer.request(server.receive(socket))
                XCTAssertEqual(request["operation"] as? String, "identity")
                try server.reply(socket, valid.merging(fields) { _, replacement in replacement })
            }
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        XCTAssertEqual(try pool.worldEndpoint(), .init(port: 51478, serverID: "world"))
        for _ in invalid { XCTAssertThrowsError(try pool.worldEndpoint()) }
        wait(for: [complete], timeout: 5)
    }

    func testIdleFeedDoesNotRelaunchAStoppedWorld() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        XCTAssertEqual(unlink(server.path), 0)
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        pool.startUnavailableWorld = { _ in XCTFail("An observer must not start a world") }
        XCTAssertThrowsError(try pool.worldEndpoint())
    }

    // Exercise the bundled Lisp, not a test double. Run mutations only in a
    // freshly created HOME with private XDG roots and no provider credentials.
    func testIsolatedAutolithWorldWhenConfigured() throws {
        let env = ProcessInfo.processInfo.environment
        guard let executable = env["AUTOLITH_TEST_EXECUTABLE"], executable.hasPrefix("/") else {
            throw XCTSkip("Set AUTOLITH_TEST_EXECUTABLE to an absolute Autolith launcher path.")
        }
        let root = URL(fileURLWithPath: "/tmp/remote-" + UUID().uuidString.prefix(12))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let environment = [
            "AUTOLITH_EXECUTABLE": executable, "DO_NOT_TRACK": "1",
            "HOME": root.path, "TMPDIR": root.path + "/", "LANG": "en_US.UTF-8",
            "PATH": env["PATH"] ?? "/usr/bin:/bin",
            "XDG_DATA_HOME": root.path + "/d", "XDG_CACHE_HOME": root.path + "/cache",
            "XDG_CONFIG_HOME": root.path + "/c", "XDG_STATE_HOME": root.path + "/s"
        ]
        func stopWorld() throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.currentDirectoryURL = root
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.arguments = ["stop"]
            try process.run()
            process.waitUntilExit()
            guard process.terminationReason == .exit, process.terminationStatus == 0 else {
                enum FixtureError: Error { case stopFailed(Int32) }
                throw FixtureError.stopFailed(process.terminationStatus)
            }
        }
        let backend = try ManagedBackend(environment: environment)
        defer {
            do {
                try stopWorld()
                try FileManager.default.removeItem(at: root)
            } catch {
                XCTFail("Could not clean up \(root.path): \(error)")
            }
        }
        try backend.start()
        let pool = backend.backend
        func call(_ operation: String, _ fields: [String: Any] = [:]) throws -> [String: Any] {
            var request = fields
            request["operation"] = operation
            let data = try pool.call(JSONSerialization.data(withJSONObject: request))
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        XCTAssertTrue(try XCTUnwrap(call("list")["sessions"] as? [Any]).isEmpty)
        let workspace = root.appendingPathComponent("work")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        let created = try call("create", ["workspace": workspace.path, "permissions": "ask"])
        let id = try XCTUnwrap(created["id"] as? String)
        let channel = ["id": id]
        let native = try DaemonConnection(pool.worldEndpoint())
        _ = try native.subscribe(channel: id)
        native.shutdown()
        func status() throws -> [String: Any] {
            let rows = try XCTUnwrap(call("list")["sessions"] as? [[String: Any]])
            return try XCTUnwrap(rows.first { $0["id"] as? String == id }, "Channel \(id) missing from \(rows)")
        }
        XCTAssertEqual(try status()["permissions"] as? String, "ask")
        XCTAssertNotNil(try call("catalog", channel)["completions"])
        XCTAssertNotNil(try call("delete", channel)["error"])
        XCTAssertNotNil(try call("tell", ["id": id, "message": "(+ 1"])["error"])
        for message in ["(+ 20 22)", "(+ 40 3)"] {
            XCTAssertEqual(try call("tell", ["id": id, "message": message])["ok"] as? Bool, true)
        }
        // Submission acknowledges admission. Wait for the channel to run the
        // operation before inspecting its result or requesting shutdown.
        func transcript(until count: Int) throws -> [[String: Any]] {
            let deadline = Date().addingTimeInterval(8)
            while true {
                let events = try XCTUnwrap(call("transcript", channel)["events"] as? [[String: Any]])
                if events.count >= count || Date() >= deadline { return events }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        let events = try transcript(until: 2)
        XCTAssertEqual(Set(events.compactMap { $0["id"] as? String }).count, 2)
        XCTAssertTrue((events.first?["text"] as? String)?.contains("42") == true)
        XCTAssertEqual(try call("pause", channel)["ok"] as? Bool, true)
        XCTAssertEqual(try status()["state"] as? String, "paused")
        XCTAssertEqual(try call("resume", channel)["id"] as? String, id)
        // A valid rename persists a fresh channel without using a model.
        let rename = ["id": id, "message": "(rename \"RemoteFixture\")"]
        XCTAssertEqual(try call("tell", rename)["ok"] as? Bool, true)
        XCTAssertEqual(try transcript(until: 3).count, 3)
        func stop() throws {
            XCTAssertEqual(try call("kill", channel)["ok"] as? Bool, true)
            let deadline = Date().addingTimeInterval(8)
            while try status()["state"] as? String != "stopped", Date() < deadline {
                Thread.sleep(forTimeInterval: 0.1)
            }
            XCTAssertEqual(try status()["state"] as? String, "stopped")
        }
        try stop()
        let saved = try XCTUnwrap(call("transcript", channel)["events"] as? [[String: Any]])
        XCTAssertEqual(saved.count, 3)
        XCTAssertTrue((saved.first?["text"] as? String)?.contains("42") == true)
        let ask = ["id": id, "permissions": "ask"]
        XCTAssertEqual(try call("resume", ask)["id"] as? String, id)

        // Add two synthetic internal prompts only to the disposable world.
        // Its public transcript must expose the operation summary alone.
        let rpc = ManagementRPC(socketPath: backend.socketPath, tokenPath: backend.tokenPath)
        _ = try rpc.evaluate("""
        (let* ((server (world-server-local (configuration-create :defer-provider-validation-p t)))
               (host (world-server--find-host server \(ManagementForm.quote(id))))
               (conversation (application-conversation (world-host-application host))))
          (conversation-append-user-message conversation "private wakeup" :automatic-p t)
          (conversation-append-user-message conversation "private envelope" :automatic-p t
                                            :operation-request '(:operation "fixture" :summary "public summary"))
          t)
        """)
        let visible = try transcript(until: 4)
        XCTAssertEqual(visible.count, 4)
        XCTAssertEqual(visible.last?["text"] as? String, "public summary")

        // Changing models after the first segment leaves its header unchanged.
        // Check the list and the selected channel against the live selection.
        let model = try status()["model"] as? String == "chatgpt/gpt-6.1-sol"
            ? "chatgpt/gpt-6.2-sol" : "chatgpt/gpt-6.1-sol"
        XCTAssertEqual(try call("tell", ["id": id, "message": "(model \"\(model)\")"])["ok"] as? Bool, true)
        XCTAssertEqual(try transcript(until: 5).count, 5)
        let selected = try status()
        XCTAssertEqual(selected["model"] as? String, model)
        XCTAssertEqual(try call("tell", ["id": id, "message": "(permissions :auto)"])["ok"] as? Bool, true)
        XCTAssertEqual(try transcript(until: 6).count, 6)
        try stop()
        XCTAssertEqual(try status()["model"] as? String, model)
        let stopped = try XCTUnwrap(call("transcript-source", channel)["status"] as? [String: Any])
        XCTAssertEqual(stopped["model"] as? String, model)
        XCTAssertEqual(stopped["effort"] as? String, selected["effort"] as? String)
        XCTAssertNotNil(try call("resume", ask)["error"])
        XCTAssertEqual(try status()["state"] as? String, "stopped")
        XCTAssertEqual(try call("resume", channel)["id"] as? String, id)
        XCTAssertEqual(try status()["permissions"] as? String, "auto")
        try stop()
        XCTAssertEqual(try call("delete", channel)["ok"] as? Bool, true)
        XCTAssertTrue(try XCTUnwrap(call("list")["sessions"] as? [Any]).isEmpty)
        XCTAssertNotNil(try call("resume", channel)["error"])
    }

    func testSendsNoSecondRequestWhileTheFirstIsUnanswered() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let blocked = expectation(description: "world is answering the catalog")
        let done = expectation(description: "both callers finished")
        done.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0), started = DispatchSemaphore(value: 0)
        defer { release.signal() }
        var early = false
        server.serve { socket in
            try server.authenticate(socket)
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "catalog")
            blocked.fulfill()
            _ = release.wait(timeout: .now() + 5)
            var pending = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
            early = poll(&pending, 1, 0) > 0
            try server.reply(socket, ["models": [], "completions": []])
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "tell")
            try server.reply(socket, ["ok": true])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        DispatchQueue.global().async {
            defer { done.fulfill() }
            do { _ = try pool.call(Data(#"{"operation":"catalog"}"#.utf8)) } catch { XCTFail("Catalog failed: \(error)") }
        }
        wait(for: [blocked], timeout: 3)
        DispatchQueue.global().async {
            defer { done.fulfill() }
            started.signal()
            do { _ = try pool.call(Data(#"{"operation":"tell","id":"s","message":"hello"}"#.utf8)) } catch { XCTFail("Tell failed: \(error)") }
        }
        started.wait()
        // Give the second caller time to reach the wire if the pool failed to hold it back.
        Thread.sleep(forTimeInterval: 0.2)
        release.signal()
        wait(for: [done], timeout: 3)
        XCTAssertFalse(early, "the second request was sent before the first reply")
    }

    func testServesTheListSnapshotWhileTheConnectionIsBusy() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let blocked = expectation(description: "world is answering the catalog")
        let done = expectation(description: "catalog finished")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        server.serve { socket in
            try server.authenticate(socket)
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "list")
            try server.reply(socket, ["sessions": [["id": "a"]]])
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "catalog")
            blocked.fulfill()
            _ = release.wait(timeout: .now() + 5)
            try server.reply(socket, ["models": [], "completions": []])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        _ = try pool.call(Data(#"{"operation":"list"}"#.utf8))
        DispatchQueue.global().async {
            defer { done.fulfill() }
            do { _ = try pool.call(Data(#"{"operation":"catalog"}"#.utf8)) } catch { XCTFail("Catalog failed: \(error)") }
        }
        wait(for: [blocked], timeout: 3)
        let cached = try JSONSerialization.jsonObject(with: pool.call(Data(#"{"operation":"list"}"#.utf8),
                                                                     deadline: .now() + 0.5)) as? [String: Any]
        XCTAssertEqual((cached?["sessions"] as? [[String: String]])?.first?["id"], "a")
        release.signal()
        wait(for: [done], timeout: 3)
    }

    func testRejectsARequestWhoseFormExceedsTheSourceLimitWithoutSending() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        // Under the JSON request limit, but quotes double twice: once in JSON, once in Lisp.
        let message = String(repeating: "\"", count: 100_000)
        XCTAssertThrowsError(try pool.call(JSONSerialization.data(withJSONObject: ["operation": "tell", "id": "s", "message": message]))) { error in
            XCTAssertTrue(error.localizedDescription.contains("It was not sent."), error.localizedDescription)
        }
        var pending = pollfd(fd: server.listener, events: Int16(POLLIN), revents: 0)
        XCTAssertEqual(poll(&pending, 1, 100), 0, "the bridge must not connect for a rejected request")
    }

    func testRoutesJSONWithoutReaderInjectionAndReusesConnection() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let complete = expectation(description: "requests")
        let message = "\") (error \"injected\") ;\nλ\\"
        server.serve { socket in
            defer { complete.fulfill() }
            try server.authenticate(socket)
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "identity")
            try server.reply(socket, ["id": "world-1"])
            let request = try ManagementTestServer.request(server.receive(socket))
            XCTAssertEqual(request["operation"] as? String, "tell")
            XCTAssertEqual(request["message"] as? String, message)
            try server.reply(socket, ["ok": true])
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "list")
            try server.reply(socket, ["sessions": [["id": "a"], ["id": "s"]]])
            let stop = try ManagementTestServer.request(server.receive(socket))
            XCTAssertEqual(stop["operation"] as? String, "stop-idle")
            XCTAssertEqual(stop["id"] as? String, "s")
            try server.reply(socket, ["ok": true])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        try pool.checkConnection()
        _ = try pool.call(JSONSerialization.data(withJSONObject: ["operation": "tell", "id": "s", "message": message]))
        let reply = try JSONSerialization.jsonObject(with: pool.call(Data(#"{"operation":"list"}"#.utf8))) as? [String: Any]
        XCTAssertEqual((reply?["sessions"] as? [[String: String]])?.map { $0["id"] }, ["a", "s"])
        // The fixture serves no additional list request: this must reuse the list snapshot.
        let cached = try JSONSerialization.jsonObject(with: pool.call(Data(#"{"operation":"list"}"#.utf8))) as? [String: Any]
        XCTAssertEqual((cached?["sessions"] as? [[String: String]])?.map { $0["id"] }, ["a", "s"])
        _ = try pool.call(Data(#"{"operation":"stop-idle","id":"s"}"#.utf8))
        wait(for: [complete], timeout: 5)
    }

    func testCheckConnectionRequiresWorldIdentity() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let complete = expectation(description: "identity requested")
        server.serve { socket in
            defer { complete.fulfill() }
            try server.authenticate(socket)
            _ = try server.receive(socket)
            try server.reply(socket, ["error": "no world"])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        XCTAssertThrowsError(try pool.checkConnection())
        wait(for: [complete], timeout: 5)
    }

    func testFollowsTranscriptPagesFromTheCursor() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let complete = expectation(description: "pages served")
        server.serve { socket in
            defer { complete.fulfill() }
            try server.authenticate(socket)
            var request = try ManagementTestServer.request(server.receive(socket))
            XCTAssertEqual(request["after"] as? Int, 5)
            try server.reply(socket, ["events": [["id": "6"], ["id": "7"]], "more": true,
                                      "truncated": true, "replaceEvents": false])
            request = try ManagementTestServer.request(server.receive(socket))
            XCTAssertEqual(request["operation"] as? String, "transcript")
            XCTAssertEqual(request["after"] as? Int, 7)
            try server.reply(socket, ["events": [["id": "8"]], "more": false, "replaceEvents": false])
        }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        let data = try pool.call(Data(#"{"operation":"transcript","id":"s","after":5}"#.utf8))
        let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual((reply?["events"] as? [[String: Any]])?.compactMap { $0["id"] as? String }, ["6", "7", "8"])
        XCTAssertEqual(reply?["replaceEvents"] as? Bool, false)
        XCTAssertEqual(reply?["truncated"] as? Bool, true)
        XCTAssertNil(reply?["more"])
        wait(for: [complete], timeout: 5)
    }

    func testRejectsArbitraryOperationsBeforeConnecting() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        for operation in ["evaluate", "identity", "rpc-handshake"] {
            XCTAssertThrowsError(try pool.call(JSONSerialization.data(withJSONObject: ["operation": operation])))
        }
    }

    func testStartsAStoppedWorldAndRetriesTheRequest() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        server.serve { socket in
            try server.authenticate(socket)
            XCTAssertEqual(try ManagementTestServer.request(server.receive(socket))["operation"] as? String, "tell")
            try server.reply(socket, ["ok": true])
        }
        // The world is stopped: its socket is gone until the start hook brings it back.
        let parked = server.path + ".parked"
        XCTAssertEqual(rename(server.path, parked), 0)
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        var starts = 0
        pool.startUnavailableWorld = { _ in
            starts += 1
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { _ = rename(parked, server.path) }
        }
        let reply = try pool.call(Data(#"{"operation":"tell","id":"s","message":"hello"}"#.utf8),
                                  deadline: .now() + 5)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: reply) as? [String: Bool], ["ok": true])
        XCTAssertEqual(starts, 1)
    }

    func testReportsAStoppedWorldWithoutAStartHook() throws {
        let server = try ManagementTestServer()
        defer { server.stop() }
        XCTAssertEqual(unlink(server.path), 0)
        let pool = try BackendPool(socketPath: server.path, tokenPath: server.tokenPath)
        XCTAssertThrowsError(try pool.call(Data(#"{"operation":"catalog"}"#.utf8))) { error in
            XCTAssertEqual(error.localizedDescription, "The Autolith world server is not running.")
        }
    }
}
