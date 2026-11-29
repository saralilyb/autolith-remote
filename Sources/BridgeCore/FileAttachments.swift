import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Files sent with a message. Unlike photos they stay on disk, in one folder per day under an
/// upload root outside every workspace, so the agent can open them by path in later turns too.
public enum FileAttachments {
    public static let countLimit = 4
    public static let byteLimit = 8 * 1024 * 1024

    public struct Upload: Equatable {
        public let name: String
        public let data: Data
    }

    /// Decode `items`, each `{"name": String, "data": base64}`, before anything is written.
    public static func decode(_ items: [Any]) throws -> [Upload] {
        guard items.count <= countLimit else { throw BridgeError.invalid("Attach at most \(countLimit) files.") }
        return try items.map { item in
            guard let object = item as? [String: Any], let text = object["data"] as? String,
                  let data = Data(base64Encoded: text) else { throw BridgeError.invalid("A file could not be read.") }
            guard data.count <= byteLimit else { throw BridgeError.invalid("A file is larger than 8 MB.") }
            return Upload(name: safeName(object["name"] as? String ?? ""), data: data)
        }
    }

    /// Write each upload as a new 0600 file in `root/YYYY-MM-DD/`, numbering the name instead of
    /// replacing an existing file. Nothing is left behind when a write fails.
    public static func store(_ uploads: [Upload], under root: URL, on date: Date = Date()) throws -> [URL] {
        guard !uploads.isEmpty else { return [] }
        let directory = root.appendingPathComponent(day(date))
        try PrivateFile.createDirectory(at: directory)
        var written: [URL] = []
        do {
            for upload in uploads { written.append(try writeNew(upload, in: directory)) }
        } catch {
            for url in written { unlink(url.path) }
            throw error
        }
        return written
    }

    /// The text added to the message so the agent knows where the files are.
    public static func note(_ urls: [URL]) -> String {
        "Attached files:\n" + urls.map { "- " + $0.path }.joined(separator: "\n")
    }

    /// One visible path component: no slashes, colons or control characters, no leading dot,
    /// at most 200 bytes with its extension kept.
    static func safeName(_ name: String) -> String {
        var cleaned = String(String.UnicodeScalarView(name.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || scalar == "/" || scalar == ":" ? "_" : scalar
        })).trimmingCharacters(in: .whitespaces)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.isEmpty { return "file" }
        var (stem, suffix) = split(cleaned)
        if suffix.utf8.count > 16 { stem = cleaned; suffix = "" }
        while stem.utf8.count + suffix.utf8.count > 200 { stem.removeLast() }
        return stem + suffix
    }

    /// The name before its extension, and the extension with its dot.
    private static func split(_ name: String) -> (String, String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        return (String(name[..<dot]), String(name[dot...]))
    }

    private static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func writeNew(_ upload: Upload, in directory: URL) throws -> URL {
        let (stem, suffix) = split(upload.name)
        for number in 1...100 {
            let url = directory.appendingPathComponent(number == 1 ? upload.name : "\(stem) \(number)\(suffix)")
            let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if descriptor < 0 && errno == EEXIST { continue }
            guard descriptor >= 0 else { throw BridgeError.invalid("Could not store \(upload.name).") }
            defer { close(descriptor) }
            guard writeAll(upload.data, to: descriptor) else {
                unlink(url.path)
                throw BridgeError.invalid("Could not store \(upload.name).")
            }
            return url
        }
        throw BridgeError.invalid("Too many files named \(upload.name) today.")
    }

    private static func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < buffer.count {
                let count = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }
}
