import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers

// Images picked in the message bar. They're shrunk on the phone before sending, so a message with
// a few photos stays small; the Mac saves them and gives Claude their file paths.
struct Attachment: Identifiable, Equatable {
    let id = UUID()
    let preview: UIImage
    let jpeg: Data

    init?(_ image: UIImage) {
        guard let data = Self.prepare(image), let small = UIImage(data: data) else { return nil }
        preview = small
        jpeg = data
    }

    // Longest side at most 2048 px, JPEG quality 0.8: plenty for Claude to read screenshots and photos.
    static func prepare(_ image: UIImage, maxSide: CGFloat = 2048) -> Data? {
        let size = image.size
        let scale = min(1, maxSide / max(size.width, size.height))
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return resized.jpegData(compressionQuality: 0.8)
    }
}

/// A document picked from Files (PDF, Word, text or code). Sent as it is; the Mac saves it for Claude.
struct FileAttachment: Identifiable, Equatable, Codable {
    var id = UUID()
    let name: String
    let data: Data

    static let maxFiles = 3
    static let maxFileBytes = 10 << 20
    static let maxTotalBytes = 12 << 20

    static var pickerTypes: [UTType] {
        var types: [UTType] = [.pdf, .text, .json, .xml, .sourceCode, .rtf]
        for ext in ["docx", "doc", "odt", "md", "csv", "log", "yaml", "yml", "toml"] {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        return types
    }

    var icon: String {
        switch (name as NSString).pathExtension.lowercased() {
        case "pdf": "doc.richtext"
        case "doc", "docx", "odt", "rtf": "doc.text"
        case "csv", "tsv": "tablecells"
        case "json", "xml", "yaml", "yml", "py", "js", "ts", "swift", "html", "sh": "chevron.left.forwardslash.chevron.right"
        default: "doc.plaintext"
        }
    }
}

/// What the Mac writes when the message has only attachments. Must match the bridge's wording
/// (server.js, 'send'), because the chat matches your sent bubble to the message by its text.
func defaultAttachmentText(images: Int, files: Int) -> String {
    if files > 0 && images == 0 { return "Please look at the attached file." }
    if images > 0 && files == 0 { return "Please look at the attached image." }
    return "Please look at the attachments."
}

/// Small removable thumbnails and file chips shown above the message box.
struct AttachmentStrip: View {
    @Binding var attachments: [Attachment]
    @Binding var files: [FileAttachment]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(files) { f in
                    HStack(spacing: 8) {
                        Image(systemName: f.icon).foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(f.name).font(.caption.weight(.semibold)).lineLimit(1)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(f.data.count), countStyle: .file))
                                .font(.caption2).foregroundStyle(Theme.secondary)
                        }
                        .frame(maxWidth: 150, alignment: .leading)
                    }
                    .padding(.horizontal, 12).frame(height: 64)
                    .glassPanel(cornerRadius: 14)
                    .overlay(alignment: .topTrailing) {
                        Button { files.removeAll { $0.id == f.id } } label: {
                            Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                                .frame(width: 22, height: 22)
                                .foregroundStyle(.white)
                                .glassEffect(.clear.tint(.black.opacity(0.4)).interactive(), in: Circle())
                        }
                        .offset(x: 6, y: -6)
                    }
                }
                ForEach(attachments) { a in
                    Image(uiImage: a.preview)
                        .resizable().scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(alignment: .topTrailing) {
                            Button { attachments.removeAll { $0.id == a.id } } label: {
                                Image(systemName: "xmark").font(.system(size: 10, weight: .bold))
                                    .frame(width: 22, height: 22)
                                    .foregroundStyle(.white)
                                    .glassEffect(.clear.tint(.black.opacity(0.4)).interactive(), in: Circle())
                            }
                            .offset(x: 6, y: -6)
                        }
                }
            }
            .padding(.horizontal, 4).padding(.top, 8)
        }
    }
}

/// The system camera, for "Take Photo".
struct CameraPicker: UIViewControllerRepresentable {
    let onImage: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.onImage(image) }
            parent.dismiss()
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}

/// "[Image attached from my phone: /path]" lines in a sent message, shown as a short label instead.
enum AttachedImageText {
    static let pattern = try! NSRegularExpression(pattern: #"\n*\[Image attached from my phone: [^\]]+\]"#)
    // "[File attached from my phone: /…/2026-…-report.txt (text of report.docx)]": shown as the original name.
    static let filePattern = try! NSRegularExpression(pattern: #"\n*\[File attached from my phone: ([^\]]+?)(?: \(([^)]*)\))?\]"#)

    static func split(_ text: String) -> (text: String, images: Int, files: [String]) {
        var range = NSRange(text.startIndex..., in: text)
        let count = pattern.numberOfMatches(in: text, range: range)
        let files: [String] = filePattern.matches(in: text, range: range).compactMap { m in
            guard let path = Range(m.range(at: 1), in: text) else { return nil }
            let note = Range(m.range(at: 2), in: text).map { String(text[$0]) }
            let name = note?.replacingOccurrences(of: "text of ", with: "")
            return name ?? (String(text[path]) as NSString).lastPathComponent
        }
        guard count > 0 || !files.isEmpty else { return (text, 0, []) }
        var stripped = pattern.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        range = NSRange(stripped.startIndex..., in: stripped)
        stripped = filePattern.stringByReplacingMatches(in: stripped, range: range, withTemplate: "")
        return (stripped.trimmingCharacters(in: .whitespacesAndNewlines), count, files)
    }
}
