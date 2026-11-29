import XCTest
@testable import BridgeCore

final class FileAttachmentsTests: XCTestCase {
    private func withRoot(_ body: (URL) throws -> Void) throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: parent) }
        try body(parent.appendingPathComponent("uploads"))
    }

    private func item(_ name: String, _ text: String) -> [String: Any] {
        ["name": name, "data": Data(text.utf8).base64EncodedString()]
    }

    func testStoresFilesInADatedFolderWithoutReplacingAny() throws {
        try withRoot { root in
            let date = Date(timeIntervalSince1970: 1_800_000_000)
            let uploads = try FileAttachments.decode([item("notes.txt", "one"), item("notes.txt", "two")])
            let files = try FileAttachments.store(uploads, under: root, on: date)
            XCTAssertEqual(files.map(\.lastPathComponent), ["notes.txt", "notes 2.txt"])
            XCTAssertEqual(try String(contentsOf: files[1], encoding: .utf8), "two")
            let again = try FileAttachments.store([uploads[0]], under: root, on: date)
            XCTAssertEqual(again.map(\.lastPathComponent), ["notes 3.txt"])
            let mode = try FileManager.default.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600)
            XCTAssertEqual(files[0].deletingLastPathComponent().deletingLastPathComponent().path, root.path)
            XCTAssertEqual(FileAttachments.note(files), "Attached files:\n- \(files[0].path)\n- \(files[1].path)")
        }
    }

    func testNamesStayInsideTheFolder() {
        XCTAssertEqual(FileAttachments.safeName("../../.ssh/authorized_keys"), "_.._.ssh_authorized_keys")
        XCTAssertEqual(FileAttachments.safeName(".env"), "env")
        XCTAssertEqual(FileAttachments.safeName("a\nb:c.pdf"), "a_b_c.pdf")
        XCTAssertEqual(FileAttachments.safeName("  "), "file")
        let long = FileAttachments.safeName(String(repeating: "x", count: 300) + ".pdf")
        XCTAssertEqual(long.utf8.count, 200)
        XCTAssertTrue(long.hasSuffix(".pdf"))
    }

    func testRejectsBadUploadsBeforeWriting() {
        XCTAssertThrowsError(try FileAttachments.decode([["name": "a", "data": "not base64!"]]))
        XCTAssertThrowsError(try FileAttachments.decode(["a"]))
        XCTAssertThrowsError(try FileAttachments.decode(Array(repeating: item("a", "b"), count: 5)))
        XCTAssertEqual(try FileAttachments.decode([]), [])
    }
}
