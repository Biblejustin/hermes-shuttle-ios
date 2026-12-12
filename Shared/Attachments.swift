import Foundation
import ImageIO
import PDFKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Something sent along with a message. The runs API takes text and images only
/// (`file` parts are refused server-side), so photos go as inline `image_url` parts and
/// documents are turned into text on the phone. A scanned PDF with no text layer goes
/// as page images instead.
struct Attachment: Identifiable, Equatable, Sendable {
    enum Payload: Equatable, Sendable {
        case jpeg(Data)
        case text(String)
    }

    let id = UUID()
    let name: String
    let payload: Payload
    let thumbnail: Data?
    var note: String? = nil

    var isImage: Bool {
        if case .jpeg = payload { return true }
        return false
    }

    /// Bytes this adds to the request body (images travel as base64).
    var wireSize: Int {
        switch payload {
        case .jpeg(let data): return data.count * 4 / 3 + 64
        case .text(let text): return text.utf8.count + 128
        }
    }

    var preview: AttachmentPreview {
        AttachmentPreview(id: id, name: name, thumbnail: thumbnail, isImage: isImage)
    }
}

/// What a sent message keeps for display: the thumbnail and name, not the payload.
struct AttachmentPreview: Identifiable, Equatable, Codable {
    let id: UUID
    let name: String
    let thumbnail: Data?
    let isImage: Bool
}

/// What one message may carry, and the shape the runs API takes it in.
enum RunInput {
    static let maxAttachments = 10
    /// Hermes refuses request bodies over 10 MB; leave room for the JSON around them.
    static let maxRequestBytes = 9_000_000

    static func size(text: String, attachments: [Attachment]) -> Int {
        attachments.reduce(text.utf8.count) { $0 + $1.wireSize }
    }

    static func tooLargeMessage(_ size: Int) -> String {
        String(format: "The attachments come to %.1f MB; Hermes takes up to 9 MB in one message. Remove some and send again.",
               Double(size) / 1_000_000)
    }

    /// The `input` for POST /v1/runs: a plain string, or one user message whose content
    /// parts are the text, each document as a text part, and each image as an inline
    /// `image_url` data URL (the shape Hermes hands the model as-is).
    static func make(text: String, attachments: [Attachment]) -> JSONValue {
        guard !attachments.isEmpty else { return .string(text) }
        func textPart(_ value: String) -> JSONValue {
            .object(["type": .string("text"), "text": .string(value)])
        }
        let count = attachments.count
        var parts = [textPart(text.isEmpty ? "See the attached \(count == 1 ? "file" : "\(count) files")." : text)]
        for attachment in attachments {
            switch attachment.payload {
            case .text(let body):
                let label = attachment.name + (attachment.note.map { " (\($0))" } ?? "")
                parts.append(textPart("Attached file: \(label)\n-----\n\(body)\n----- end of \(attachment.name)"))
            case .jpeg(let data):
                parts.append(.object([
                    "type": .string("image_url"),
                    "image_url": .object(["url": .string("data:image/jpeg;base64," + data.base64EncodedString())]),
                ]))
            }
        }
        return .array([.object(["role": .string("user"), "content": .array(parts)])])
    }
}

enum AttachmentError: LocalizedError {
    case unreadable(String)
    case unsupported(String)
    case tooLarge(String)
    case empty(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let name): return "Couldn't read \(name)."
        case .unsupported(let name): return "\(name) can't be sent. Hermes takes photos, PDFs and text files."
        case .tooLarge(let name): return "\(name) is larger than 25 MB."
        case .empty(let name): return "\(name) has no readable text."
        }
    }
}

enum AttachmentMaker {
    static let maxImageSide: CGFloat = 1600
    static let jpegQuality: CGFloat = 0.75
    static let maxTextCharacters = 120_000
    static let maxFileBytes = 25 * 1024 * 1024
    static let maxScannedPages = 4

    // MARK: Images

    static func image(_ image: UIImage, name: String) -> Attachment? {
        let scaled = resized(image, maxSide: maxImageSide)
        guard let jpeg = scaled.jpegData(compressionQuality: jpegQuality) else { return nil }
        return Attachment(name: name, payload: .jpeg(jpeg), thumbnail: thumbnail(of: scaled))
    }

    static func image(data: Data, name: String) throws -> Attachment {
        // Scaled while decoding: a 48 MP photo decoded whole is ~190 MB, past what the share
        // extension may use. Falls back to a full decode for anything ImageIO won't thumbnail.
        if let small = downsampled(data, maxSide: maxImageSide), let attachment = image(small, name: name) {
            return attachment
        }
        guard let ui = UIImage(data: data), let attachment = image(ui, name: name) else {
            throw AttachmentError.unreadable(name)
        }
        return attachment
    }

    /// At most `maxSide` pixels on the long edge, the photo's orientation applied.
    static func downsampled(_ data: Data, maxSide: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData,
                                                       [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    /// Redraws at most `maxSide` pixels on the long edge. Drawing applies the photo's
    /// orientation, and the white fill keeps transparent PNGs from turning black.
    static func resized(_ image: UIImage, maxSide: CGFloat) -> UIImage {
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let longest = max(pixels.width, pixels.height)
        let factor = longest > maxSide ? maxSide / longest : 1
        let target = CGSize(width: max(1, (pixels.width * factor).rounded()),
                            height: max(1, (pixels.height * factor).rounded()))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: target))
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    static func thumbnail(of image: UIImage) -> Data? {
        resized(image, maxSide: 240).jpegData(compressionQuality: 0.7)
    }

    // MARK: Files

    /// A file from the Files picker.
    static func file(at url: URL) throws -> [Attachment] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let values = try? url.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey])
        if let size = values?.fileSize, size > maxFileBytes { throw AttachmentError.tooLarge(name) }
        let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension)

        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw AttachmentError.unreadable(name) }
        guard data.count <= maxFileBytes else { throw AttachmentError.tooLarge(name) }

        if let type, type.conforms(to: .image) { return [try image(data: data, name: name)] }
        if let type, type.conforms(to: .pdf) { return try pdf(data: data, name: name) }
        if let type, type.conforms(to: .rtf),
           let rich = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                              documentAttributes: nil) {
            return [try text(rich.string, name: name)]
        }
        // Anything else that decodes as text (code, CSV, JSON, Markdown, logs). A NUL byte
        // means binary that happened to decode.
        if let decoded = String(data: data, encoding: .utf8), !decoded.contains("\u{0}") {
            return [try text(decoded, name: name)]
        }
        throw AttachmentError.unsupported(name)
    }

    static func text(_ text: String, name: String) throws -> Attachment {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AttachmentError.empty(name) }
        var body = text
        var note: String?
        if body.count > maxTextCharacters {
            body = String(body.prefix(maxTextCharacters))
            note = "first \(maxTextCharacters.formatted()) characters"
        }
        return Attachment(name: name, payload: .text(body), thumbnail: nil, note: note)
    }

    /// The PDF's text layer, page by page. A scan has (almost) none, so its first pages
    /// go as images and the model reads them.
    static func pdf(data: Data, name: String) throws -> [Attachment] {
        guard let document = PDFDocument(data: data), document.pageCount > 0 else {
            throw AttachmentError.unreadable(name)
        }
        let pages = (0..<document.pageCount).map { document.page(at: $0)?.string ?? "" }
        let letters = pages.joined().filter { !$0.isWhitespace }.count
        if letters >= 20 * document.pageCount || letters >= 2_000 {
            let body = pages.enumerated()
                .map { "[Page \($0.offset + 1)]\n\($0.element.trimmingCharacters(in: .whitespacesAndNewlines))" }
                .joined(separator: "\n\n")
            var attachment = try text(body, name: name)
            let pageNote = "\(document.pageCount) page\(document.pageCount == 1 ? "" : "s")"
            attachment.note = [pageNote, attachment.note].compactMap { $0 }.joined(separator: ", ")
            return [attachment]
        }
        let count = min(document.pageCount, maxScannedPages)
        var images: [Attachment] = []
        for index in 0..<count {
            guard let page = document.page(at: index) else { continue }
            let rendered = page.thumbnail(of: CGSize(width: maxImageSide, height: maxImageSide), for: .mediaBox)
            if var attachment = image(rendered, name: "\(name) p.\(index + 1)") {
                if index == 0, document.pageCount > count {
                    attachment.note = "first \(count) of \(document.pageCount) pages"
                }
                images.append(attachment)
            }
        }
        guard !images.isEmpty else { throw AttachmentError.empty(name) }
        return images
    }
}

// MARK: - Views

struct AttachmentChip: View {
    let name: String
    let thumbnail: Data?
    let isImage: Bool

    var body: some View {
        if isImage, let thumbnail, let image = UIImage(data: thumbnail) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(name)
        } else {
            HStack(spacing: 6) {
                Image(systemName: isImage ? "photo" : "doc.text")  // an image from history has no thumbnail
                Text(name).font(.caption).lineLimit(2)
            }
            .padding(.horizontal, 10)
            .frame(height: 60)
            .frame(maxWidth: 220)
            .fixedSize(horizontal: true, vertical: false)  // as wide as the name, up to 220
            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// Attachments waiting to be sent, above the text field.
struct AttachmentStrip: View {
    let attachments: [Attachment]
    let preparing: Bool
    let remove: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(attachments) { attachment in
                    AttachmentChip(name: attachment.name, thumbnail: attachment.thumbnail, isImage: attachment.isImage)
                        .overlay(alignment: .topTrailing) {
                            Button { remove(attachment.id) } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 20))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.65))
                            }
                            .offset(x: 7, y: -7)
                            .accessibilityLabel("Remove \(attachment.name)")
                        }
                }
                if preparing {
                    ProgressView().frame(width: 60, height: 60)
                }
            }
            .padding(.top, 8)
            .padding(.trailing, 8)
        }
    }
}
