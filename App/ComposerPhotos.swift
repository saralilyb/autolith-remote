import PencilKit
import PhotosUI
import SwiftUI
import UIKit
import VisionKit

/// A photo waiting in the composer, already scaled and encoded for sending.
struct ComposerPhoto: Identifiable, Sendable {
    static let limit = 4
    /// Autolith scales larger images down to this size anyway.
    static let maximumDimension: CGFloat = 2048

    let id = UUID()
    let jpeg: Data
    let thumbnail: UIImage

    private init?(_ image: UIImage) {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, Self.maximumDimension / longest)
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        // Drawing applies the photo's orientation, so the JPEG is upright without metadata.
        let upright = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = upright.jpegData(compressionQuality: 0.8) else { return nil }
        self.jpeg = jpeg
        thumbnail = upright.preparingThumbnail(of: CGSize(width: 192, height: 192 * size.height / size.width)) ?? upright
    }

    /// Prepare a photo away from the main thread.
    static func prepare(_ image: UIImage) async -> ComposerPhoto? {
        await Task.detached(priority: .userInitiated) { ComposerPhoto(image) }.value
    }

    static func prepare(_ data: Data) async -> ComposerPhoto? {
        await Task.detached(priority: .userInitiated) { UIImage(data: data).flatMap(ComposerPhoto.init) }.value
    }
}

/// The composer's attach button: the camera, a document scan, the photo library, files or a
/// drawing. Images end up as photos for the next message, other files as files.
struct ComposerPhotoButton: View {
    @Binding var photos: [ComposerPhoto]
    @Binding var files: [ComposerFile]
    let enabled: Bool
    @State private var choosing = false
    @State private var capturing = false
    @State private var scanning = false
    @State private var importing = false
    @State private var drawing = false
    @State private var chosen: [PhotosPickerItem] = []
    @State private var problem: String?
    var body: some View {
        Menu {
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Camera", systemImage: "camera") { capturing = true }
            }
            if VNDocumentCameraViewController.isSupported {
                Button("Scan Document", systemImage: "doc.viewfinder") { scanning = true }
            }
            Button("Photo Library", systemImage: "photo.on.rectangle") { choosing = true }
            Button("Files", systemImage: "folder") { importing = true }
            Button("Drawing", systemImage: "scribble") { drawing = true }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 40, height: 40)
                .contentShape(Circle())
                .modifier(ComposerCircleGlass())
        }
        .disabled(!enabled || (photos.count >= ComposerPhoto.limit && files.count >= ComposerFile.limit))
        .accessibilityLabel("Attach")
        .accessibilityIdentifier("composer-attach")
        .photosPicker(isPresented: $choosing, selection: $chosen,
                      maxSelectionCount: max(1, ComposerPhoto.limit - photos.count), matching: .images)
        .onChange(of: chosen) { _, items in
            guard !items.isEmpty else { return }
            chosen = []
            Task {
                for item in items where photos.count < ComposerPhoto.limit {
                    guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
                    add(await ComposerPhoto.prepare(data))
                }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            Task {
                for url in urls {
                    let scoped = url.startAccessingSecurityScopedResource()
                    if ComposerFile.isImage(url) {
                        let data = photos.count < ComposerPhoto.limit ? try? Data(contentsOf: url) : nil
                        if scoped { url.stopAccessingSecurityScopedResource() }
                        if let data { add(await ComposerPhoto.prepare(data)) }
                    } else {
                        addFile(at: url)
                        if scoped { url.stopAccessingSecurityScopedResource() }
                    }
                }
            }
        }
        .alert("Could not attach", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK") {}
        } message: {
            Text(problem ?? "")
        }
        .fullScreenCover(isPresented: $capturing) {
            CameraPicker { image in Task { add(await ComposerPhoto.prepare(image)) } }
                .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $scanning) {
            DocumentScanner { pages in
                Task { for page in pages where photos.count < ComposerPhoto.limit { add(await ComposerPhoto.prepare(page)) } }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $drawing) {
            DrawingSheet { image in Task { add(await ComposerPhoto.prepare(image)) } }
        }
    }

    private func add(_ photo: ComposerPhoto?) {
        if let photo, photos.count < ComposerPhoto.limit { photos.append(photo) }
    }

    private func addFile(at url: URL) {
        let name = url.lastPathComponent
        guard files.count < ComposerFile.limit else { problem = "Attach at most \(ComposerFile.limit) files."; return }
        let used = photos.reduce(0) { $0 + $1.jpeg.count } + files.reduce(0) { $0 + $1.data.count }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard used + size <= ComposerFile.byteLimit else { problem = "\(name) does not fit: a message carries at most 8 MB."; return }
        guard let data = try? Data(contentsOf: url), used + data.count <= ComposerFile.byteLimit else {
            problem = "\(name) could not be read."
            return
        }
        files.append(ComposerFile(name: name, data: data))
    }
}

/// The photos and files that go with the next message.
struct ComposerPhotoStrip: View {
    @Binding var photos: [ComposerPhoto]
    @Binding var files: [ComposerFile]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(photos) { photo in
                    Image(uiImage: photo.thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel("Attached photo")
                        .overlay(alignment: .topTrailing) {
                            removeButton("Remove photo") { photos.removeAll { $0.id == photo.id } }
                        }
                }
                ForEach(files) { file in
                    Label(file.name, systemImage: "doc")
                        .font(.caption)
                        .lineLimit(1).truncationMode(.middle)
                        .padding(.leading, 10).padding(.trailing, 22)
                        .frame(maxWidth: 180, minHeight: 44)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel("Attached file, \(file.name)")
                        .overlay(alignment: .topTrailing) {
                            removeButton("Remove \(file.name)") { files.removeAll { $0.id == file.id } }
                        }
                }
            }
            .padding(.top, 4)
        }
        .scrollIndicators(.hidden)
    }

    private func removeButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: "xmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .black.opacity(0.6))
                .font(.body)
        }
        .buttonStyle(.plain)
        .padding(3)
        .accessibilityLabel(label)
    }
}

struct ComposerCircleGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: .circle)
        } else {
            content.background(.regularMaterial, in: Circle())
        }
    }
}

/// The system camera, returning one photo.
struct CameraPicker: UIViewControllerRepresentable {
    let take: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.take(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

/// The system document scanner, returning each scanned page.
struct DocumentScanner: UIViewControllerRepresentable {
    let scanned: ([UIImage]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let scanner = VNDocumentCameraViewController()
        scanner.delegate = context.coordinator
        return scanner
    }

    func updateUIViewController(_ scanner: VNDocumentCameraViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        private let parent: DocumentScanner
        init(_ parent: DocumentScanner) { self.parent = parent }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            parent.scanned((0..<scan.pageCount).map(scan.imageOfPage))
            parent.dismiss()
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { parent.dismiss() }

        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            parent.dismiss()
        }
    }
}

/// A blank canvas for a quick sketch, attached as an image on a white background.
struct DrawingSheet: View {
    let finished: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var canvas = PKCanvasView()

    var body: some View {
        NavigationStack {
            DrawingCanvas(canvas: canvas)
                .background(Color.white)
                .navigationTitle("Drawing")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Attach") {
                            finished(rendered())
                            dismiss()
                        }
                        .disabled(canvas.drawing.strokes.isEmpty)
                    }
                }
        }
    }

    /// The visible canvas, light mode, with the strokes drawn over white.
    private func rendered() -> UIImage {
        let bounds = canvas.bounds
        var strokes: UIImage!
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            strokes = canvas.drawing.image(from: bounds, scale: UIScreen.main.scale)
        }
        return UIGraphicsImageRenderer(bounds: bounds).image { context in
            UIColor.white.setFill()
            context.fill(bounds)
            strokes.draw(in: bounds)
        }
    }
}

private struct DrawingCanvas: UIViewRepresentable {
    let canvas: PKCanvasView

    func makeUIView(context: Context) -> PKCanvasView {
        canvas.drawingPolicy = .anyInput
        canvas.backgroundColor = .white
        canvas.overrideUserInterfaceStyle = .light
        canvas.tool = PKInkingTool(.pen, color: .black, width: 4)
        return canvas
    }

    func updateUIView(_ canvas: PKCanvasView, context: Context) {}
}
