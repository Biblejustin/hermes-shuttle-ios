import Foundation
import Observation
import UIKit
import UniformTypeIdentifiers

/// "Send to Hermes" from the share sheet: reads what was shared (links, text, photos, PDFs and
/// other files), lets the person add a note, and starts a new app chat with it. If the Mac
/// isn't answering, the message goes to the App Group inbox and the app sends it later. The
/// answer arrives as a notification (the push-relay plugin covers every "ios-" chat).
@MainActor @Observable
final class ShareModel {
    enum State: Equatable {
        case composing
        case sending
        case sent
        case saved
        case failed(String)
    }

    var note = ""
    private(set) var links: [URL] = []
    private(set) var texts: [String] = []
    private(set) var attachments: [Attachment] = []
    private(set) var problems: [String] = []
    private(set) var loading = true
    private(set) var state: State = .composing

    private let items: [NSExtensionItem]
    let finish: () -> Void
    let cancel: () -> Void

    init(items: [NSExtensionItem], finish: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.items = items
        self.finish = finish
        self.cancel = cancel
    }

    /// The message as Hermes gets it: the note, then shared text, then each link on its own line.
    var message: String {
        let linkLines = links.map(\.absoluteString).filter { link in !texts.contains { $0.contains(link) } }
        return ([note.trimmingCharacters(in: .whitespacesAndNewlines)] + texts + linkLines)
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    var canSend: Bool {
        !loading && state != .sending && state != .sent && (!message.isEmpty || !attachments.isEmpty)
    }

    func removeAttachment(_ id: UUID) {
        attachments.removeAll { $0.id == id }
    }

    // MARK: Reading what was shared

    func load() async {
        defer { loading = false }
        for provider in items.flatMap({ $0.attachments ?? [] }) {
            do {
                try await read(provider)
            } catch {
                problems.append(error.localizedDescription)
            }
        }
        if attachments.count > RunInput.maxAttachments {
            problems.append("Up to \(RunInput.maxAttachments) attachments per message; \(attachments.count - RunInput.maxAttachments) left out.")
            attachments = Array(attachments.prefix(RunInput.maxAttachments))
        }
    }

    private func read(_ provider: NSItemProvider) async throws {
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            let data = try await provider.data(for: .image)
            let name = provider.suggestedName ?? "Photo"
            attachments.append(try await Task.detached { try AttachmentMaker.image(data: data, name: name) }.value)
        } else if provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier) {
            let data = try await provider.data(for: .pdf)
            let name = provider.suggestedName.map { $0.hasSuffix(".pdf") ? $0 : $0 + ".pdf" } ?? "Document.pdf"
            attachments += try await Task.detached { try AttachmentMaker.pdf(data: data, name: name) }.value
        } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let url = try await provider.url()
            if url.isFileURL {
                attachments += try await Task.detached { try Self.readFile(url) }.value
            } else if !links.contains(url) {
                links.append(url)
            }
        } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            switch try await provider.text() {
            case .text(let raw):
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty, !texts.contains(text) { texts.append(text) }
            case .file(let url):  // a text file from Files: an attachment, like any other file
                attachments += try await Task.detached { try Self.readFile(url) }.value
            }
        } else if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
            let copy = try await provider.fileCopy()
            defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
            attachments += try await Task.detached { try AttachmentMaker.file(at: copy) }.value
        }
    }

    /// A file another app handed over by URL (Files does this); it may be security-scoped.
    nonisolated private static func readFile(_ url: URL) throws -> [Attachment] {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try AttachmentMaker.file(at: url)
    }

    // MARK: Sending

    func send() async {
        let text = message
        let size = RunInput.size(text: text, attachments: attachments)
        guard size <= RunInput.maxRequestBytes else {
            state = .failed(RunInput.tooLargeMessage(size))
            return
        }
        state = .sending
        let session = "ios-" + UUID().uuidString.lowercased()
        let pending = PendingMessage(id: UUID(), sessionID: session, text: text,
                                     previews: attachments.map(\.preview),
                                     input: RunInput.make(text: text, attachments: attachments),
                                     idempotencyKey: UUID().uuidString, created: .now)
        let client: HermesClient
        do { client = try SharedSettings.client() } catch {
            state = .failed(error.localizedDescription)
            return
        }
        do {
            let runID = try await client.startRun(input: pending.input, sessionID: session,
                                                  idempotencyKey: pending.idempotencyKey)
            ShareInbox.add(run: AwaitingRun(runID: runID, sessionID: session, started: .now))
            state = .sent
            try? await Task.sleep(for: .seconds(1.2))
            finish()
        } catch where HermesClient.isUnreachable(error) {
            state = ShareInbox.add(pending: pending)
                ? .saved : .failed("The Mac isn't answering, and this couldn't be saved for later. Try again when it's back.")
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

// MARK: - NSItemProvider, async

private extension NSItemProvider {
    func data(for type: UTType) async throws -> Data {
        let name = suggestedName ?? "The item"
        return try await withCheckedThrowingContinuation { continuation in
            _ = loadDataRepresentation(for: type) { data, error in
                if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? AttachmentError.unreadable(name)) }
            }
        }
    }

    func url() async throws -> URL {
        let item = try await loadItem(forTypeIdentifier: UTType.url.identifier)
        if let url = item as? URL { return url }
        if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) { return url }
        if let string = item as? String, let url = URL(string: string) { return url }
        throw AttachmentError.unreadable(suggestedName ?? "The link")
    }

    enum SharedText {
        case text(String)
        case file(URL)
    }

    func text() async throws -> SharedText {
        let item = try await loadItem(forTypeIdentifier: UTType.plainText.identifier)
        if let string = item as? String { return .text(string) }
        if let url = item as? URL, url.isFileURL { return .file(url) }
        if let data = item as? Data { return .text(String(decoding: data, as: UTF8.self)) }
        if let string = (item as? NSAttributedString)?.string { return .text(string) }
        throw AttachmentError.unreadable(suggestedName ?? "The text")
    }

    /// A copy of the file in a temporary folder of its own (the provider's URL only lasts
    /// for the callback).
    func fileCopy() async throws -> URL {
        let name = suggestedName ?? "File"
        return try await withCheckedThrowingContinuation { continuation in
            _ = loadFileRepresentation(for: .data, openInPlace: false) { url, _, error in
                guard let url else {
                    continuation.resume(throwing: error ?? AttachmentError.unreadable(name))
                    return
                }
                do {
                    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let copy = folder.appending(path: url.lastPathComponent)
                    try FileManager.default.copyItem(at: url, to: copy)
                    continuation.resume(returning: copy)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
