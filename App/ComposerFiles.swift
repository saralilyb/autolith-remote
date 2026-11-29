import Foundation
import UniformTypeIdentifiers

/// A file waiting in the composer. The bridge keeps it in the upload folder on the computer, outside
/// every workspace, and names its path in the message.
struct ComposerFile: Identifiable, Sendable {
    static let limit = 4
    /// The photos and files of one message stay under this together, so the request fits the bridge.
    static let byteLimit = 8 * 1024 * 1024

    let id = UUID()
    let name: String
    let data: Data

    var payload: [String: String] { ["name": name, "data": data.base64EncodedString()] }

    /// Whether a picked file is an image, which goes with the message as a photo instead.
    static func isImage(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: url.pathExtension)
        return type?.conforms(to: .image) ?? false
    }
}
