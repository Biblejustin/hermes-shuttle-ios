import SwiftUI
import UIKit

/// The share sheet's principal class: hosts the SwiftUI compose screen.
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        let model = ShareModel(items: items) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        } cancel: { [weak self] in
            self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        }
        let host = UIHostingController(rootView: ShareView(model: model))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }
}

struct ShareView: View {
    @Bindable var model: ShareModel
    @FocusState private var noteFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if model.loading {
                        ProgressView("Reading what you shared…").frame(maxWidth: .infinity)
                    }
                    if !model.attachments.isEmpty {
                        AttachmentStrip(attachments: model.attachments, preparing: false) { model.removeAttachment($0) }
                    }
                    ForEach(model.links, id: \.self) { url in
                        VStack(alignment: .leading, spacing: 2) {
                            Label(url.host() ?? url.absoluteString, systemImage: "link").font(.subheadline.weight(.medium))
                            Text(url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                    }
                    ForEach(model.texts, id: \.self) { text in
                        Text(text)
                            .font(.callout)
                            .lineLimit(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
                    }
                    TextField("Add a note for Hermes (optional)", text: $model.note, axis: .vertical)
                        .lineLimit(2...8)
                        .focused($noteFocused)
                        .padding(.horizontal, 12).padding(.vertical, 10)
                        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
                        .disabled(model.state == .sending || model.state == .sent)
                    ForEach(model.problems, id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    status
                }
                .padding()
            }
            .navigationTitle("Send to Hermes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if model.state == .saved {
                        EmptyView()
                    } else {
                        Button("Cancel") { model.cancel() }.disabled(model.state == .sending)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.state == .saved {
                        Button("Done") { model.finish() }
                    } else {
                        Button("Send") { Task { await model.send() } }.disabled(!model.canSend)
                    }
                }
            }
        }
        .task {
            await model.load()
            noteFocused = true
        }
    }

    @ViewBuilder private var status: some View {
        switch model.state {
        case .composing:
            Text("Starts a new chat. The answer comes as a notification and waits in the app's chat list.")
                .font(.footnote).foregroundStyle(.secondary)
        case .sending:
            ProgressView("Sending…").frame(maxWidth: .infinity)
        case .sent:
            Label("Sent to Hermes.", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).frame(maxWidth: .infinity)
        case .saved:
            Label("The Mac isn't answering. This is saved and goes out when it's back. Opening Hermes sends it sooner.",
                  systemImage: "clock")
                .font(.callout)
        case .failed(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.callout).foregroundStyle(.red)
        }
    }
}
