import PhotosUI
import SwiftUI

@main
struct HermesApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var settings: SettingsStore
    @State private var chat: ChatModel

    init() {
        let settings = SettingsStore()
        _settings = State(initialValue: settings)
        let chat = ChatModel(settings: settings)
        _chat = State(initialValue: chat)
        AppDelegate.chat = chat
    }

    @Environment(\.scenePhase) private var scenePhase
    @State private var pendingLink: ConnectLink?
    @State private var badLink = false

    var body: some Scene {
        WindowGroup {
            ChatView(chat: chat, settings: settings)
                .onOpenURL { url in
                    if let link = ConnectLink(url: url) { pendingLink = link } else { badLink = true }
                }
                .alert("Connect to Hermes?", isPresented: Binding(
                    get: { pendingLink != nil }, set: { if !$0 { pendingLink = nil } }
                ), presenting: pendingLink) { link in
                    Button("Connect") {
                        settings.baseURL = link.serverURL
                        settings.apiKey = link.apiKey
                        if let relay = link.relayURL, let relayKey = link.relayKey {
                            Push.relayURL = relay
                            Push.relayKey = relayKey
                            Push.requestPermissionAndRegister()
                            Task { await Push.registerWithRelay() }
                        }
                        chat.newChat()
                        pendingLink = nil
                    }
                    Button("Cancel", role: .cancel) { pendingLink = nil }
                } message: { link in
                    Text("Server: \(link.displayServer)\(link.relayURL == nil ? "" : "\nNotifications: on")\n\nThis replaces the server and key in Settings. Only connect with a code from your own Mac.")
                }
                .alert("Not a Hermes setup code", isPresented: $badLink) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text("Make a new code on the Mac with tools/connect_qr.swift.")
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        Task { await chat.becameActive() }
                        Task { await UpdatesStore.shared.load() }
                    case .background: chat.enteredBackground()
                    default: break
                    }
                }
        }
        .backgroundTask(.appRefresh(Outbox.refreshTaskID)) {
            await BackgroundOutbox.run()
        }
    }
}

struct ChatView: View {
    @Bindable var chat: ChatModel
    @Bindable var settings: SettingsStore
    @State private var draft = ""
    @State private var showSettings = false
    @State private var showChats = false
    @State private var chatsTab: ChatsTab = .app
    private let updates = UpdatesStore.shared
    @State private var showPhotos = false
    @State private var showCamera = false
    @State private var showFiles = false
    @State private var photoPicks: [PhotosPickerItem] = []
    @FocusState private var inputFocused: Bool

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if chat.items.isEmpty { EmptyState(hasKey: !settings.apiKey.isEmpty) }
                        ForEach(chat.items) { item in
                            MessageRow(item: item, cancel: item.waiting ? { chat.cancelPending(item.id) } : nil,
                                       note: item.waiting ? chat.macNote : nil)
                                .id(item.id)
                        }
                        if chat.isRunning && chat.items.last?.role != .assistant {
                            ProgressView().padding(.leading, 4).id("spinner")
                        }
                    }
                    .padding()
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: chat.items) {
                    withAnimation { proxy.scrollTo(chat.items.last?.id, anchor: .bottom) }
                }
            }
            .safeAreaInset(edge: .bottom) { bottomBar }
            .task { await chat.restore() }
            .navigationTitle("Hermes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { chatsTab = .app; showChats = true } label: {
                        Image(systemName: "list.bullet")
                            .overlay(alignment: .topTrailing) {
                                if updates.unread > 0 {
                                    Circle().fill(.red).frame(width: 8, height: 8).offset(x: 5, y: -4)
                                }
                            }
                    }
                    .accessibilityLabel(updates.unread > 0 ? "Chats, \(updates.unread) unread updates" : "Chats")
                    Button { chat.newChat() } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel("New chat")
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView(settings: settings) }
            .sheet(isPresented: $showChats) { ChatsView(chat: chat, tab: chatsTab) }
            .onChange(of: updates.openRequest, initial: true) {
                // A tapped update notification (initial: one that cold-launched the app).
                // An open Chats sheet handles it itself.
                guard updates.openID != nil, !showChats else { return }
                showSettings = false
                chatsTab = .updates
                showChats = true
            }
            .sheet(item: $chat.pendingApproval) { request in
                ApprovalSheet(request: request) { chat.respond($0) }
                    .presentationDetents([.medium, .large])
                    .interactiveDismissDisabled()
            }
            .sheet(item: $chat.pendingQuestion) { question in
                QuestionSheet(request: question) { chat.answer($0) }
                    .presentationDetents([.medium, .large])
                    .interactiveDismissDisabled()
            }
            .photosPicker(isPresented: $showPhotos, selection: $photoPicks,
                          maxSelectionCount: ChatModel.maxAttachments, matching: .images)
            .onChange(of: photoPicks) {
                guard !photoPicks.isEmpty else { return }
                chat.attachPhotos(photoPicks)
                photoPicks = []
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker { chat.attachCamera($0) }.ignoresSafeArea()
            }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): chat.attachFiles(urls)
                case .failure(let error): chat.noteAttachmentError(error.localizedDescription)
                }
            }
        }
    }

    private var canSend: Bool {
        chat.preparingAttachments == 0
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.draftAttachments.isEmpty)
    }

    private var attachMenu: some View {
        Menu {
            Button { showPhotos = true } label: { Label("Photo Library", systemImage: "photo.on.rectangle") }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { showCamera = true } label: { Label("Take Photo", systemImage: "camera") }
            }
            Button { showFiles = true } label: { Label("Choose File", systemImage: "doc") }
        } label: {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
        }
        .accessibilityLabel("Attach")
    }

    @ViewBuilder private var bottomBar: some View {
        if let source = chat.readOnlySource {
            HStack {
                Text("Started in \(source). Read only here.")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("New chat") { chat.newChat() }
            }
            .padding(.horizontal).padding(.vertical, 12)
            .background(.bar)
        } else {
            inputBar
        }
    }

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !chat.draftAttachments.isEmpty || chat.preparingAttachments > 0 {
                AttachmentStrip(attachments: chat.draftAttachments, preparing: chat.preparingAttachments > 0) {
                    chat.removeAttachment($0)
                }
            }
            inputRow
        }
        .padding(.horizontal).padding(.vertical, 8)
        .background(.bar)
    }

    private var inputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            attachMenu
            TextField("Ask Hermes", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($inputFocused)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.background.secondary, in: RoundedRectangle(cornerRadius: 18))
            if chat.isRunning {
                Button { chat.stop() } label: {
                    Image(systemName: "stop.circle.fill").font(.system(size: 30))
                }
                .tint(.red)
                .accessibilityLabel("Stop")
            } else {
                Button {
                    if chat.send(draft) { draft = "" }
                } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 30))
                }
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
        }
    }
}

struct EmptyState: View {
    let hasKey: Bool
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: "bolt.horizontal.circle").font(.system(size: 44)).foregroundStyle(.secondary)
            Text(hasKey ? "Ask Hermes anything." : "Add your Hermes server and key in Settings.")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }
}

struct MessageRow: View {
    let item: ChatItem
    var cancel: (() -> Void)? = nil  // set while the message waits for the Mac
    var note: String? = nil          // why the Mac isn't answering, from the push relay
    @State private var expanded = false

    var body: some View {
        switch item.role {
        case .user:
            VStack(alignment: .trailing, spacing: 6) {
                let images = item.attachments.filter(\.isImage)
                if !images.isEmpty {
                    // Rows of four, flush right like the bubble.
                    VStack(alignment: .trailing, spacing: 6) {
                        ForEach(Array(stride(from: 0, to: images.count, by: 4)), id: \.self) { start in
                            HStack(spacing: 6) {
                                ForEach(images[start..<min(start + 4, images.count)]) {
                                    AttachmentChip(name: $0.name, thumbnail: $0.thumbnail, isImage: true)
                                }
                            }
                        }
                    }
                }
                ForEach(item.attachments.filter { !$0.isImage }) {
                    AttachmentChip(name: $0.name, thumbnail: nil, isImage: false)
                }
                if !item.text.isEmpty {
                    Text(item.text)
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(Color.accentColor.opacity(item.waiting ? 0.5 : 1),
                                    in: RoundedRectangle(cornerRadius: 16))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                }
                if item.waiting {
                    HStack(spacing: 10) {
                        Label("Waiting for the Mac", systemImage: "clock")
                        if let cancel {
                            Button("Don't send", role: .destructive, action: cancel)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    if let note {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
            .padding(.leading, 40)
            .frame(maxWidth: .infinity, alignment: .trailing)
        case .assistant:
            MarkdownView(text: item.text)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .contextMenu {
                    Button { UIPasteboard.general.string = MarkdownView.plainText(item.text) } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    ShareLink(item: MarkdownView.plainText(item.text))
                }
        case .tool:
            toolRow
        case .notice:
            Text(item.text).font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
        case .error:
            Label(item.text, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(.red)
        }
    }

    private var toolRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 6) {
                    switch item.toolState {
                    case .running: ProgressView().controlSize(.mini)
                    case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                    default: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    Text(item.text).font(.footnote.monospaced())
                    if let d = item.duration {
                        Text(String(format: "%.1fs", d)).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())  // the whole row toggles, not just the name
            }
            .buttonStyle(.plain)
            if expanded {
                if let detail = item.detail, !detail.isEmpty {
                    Text(detail).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if let result = item.result, !result.isEmpty {
                    Divider()
                    Text(result).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
        .padding(10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct ApprovalSheet: View {
    let request: ApprovalRequest
    let respond: (String) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(request.description)
                    if let command = request.command {
                        Text(command)
                            .font(.callout.monospaced())
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 8))
                            .textSelection(.enabled)
                    }
                    ForEach(request.choices, id: \.self) { choice in
                        Button(role: choice == "deny" ? .destructive : nil) { respond(choice) } label: {
                            Text(label(for: choice)).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(choice == "deny" ? .red : .accentColor)
                        .controlSize(.large)
                    }
                }
                .padding()
            }
            .navigationTitle("Approve?")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private func label(for choice: String) -> String {
        switch choice {
        case "once": return "Allow once"
        case "session": return "Allow for this chat"
        case "always": return "Always allow"
        case "deny": return "Deny"
        default: return choice.capitalized
        }
    }
}

struct QuestionSheet: View {
    let request: QuestionRequest
    let answer: (String) -> Void
    @State private var typed = ""
    @State private var picks: Set<String> = []
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    MarkdownView(text: request.question)
                    if !request.choices.isEmpty {
                        if request.multiSelect { multiChoices } else { singleChoices }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        if !request.choices.isEmpty {
                            Text("Or answer in your own words").font(.footnote).foregroundStyle(.secondary)
                        }
                        TextField("Your answer", text: $typed, axis: .vertical)
                            .lineLimit(1...6)
                            .focused($typing)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
                        Button("Send answer") { answer(typed.trimmingCharacters(in: .whitespacesAndNewlines)) }
                            .buttonStyle(.bordered)
                            .disabled(typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding()
            }
            .navigationTitle("Hermes asks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Skip") { answer("") }
                }
            }
            .onAppear { if request.choices.isEmpty { typing = true } }
        }
    }

    private var singleChoices: some View {
        VStack(spacing: 10) {
            ForEach(request.choices, id: \.self) { choice in
                Button { answer(choice) } label: {
                    Text(choice).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        }
    }

    private var multiChoices: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(request.choices, id: \.self) { choice in
                Button {
                    if picks.contains(choice) { picks.remove(choice) } else { picks.insert(choice) }
                } label: {
                    Label(choice, systemImage: picks.contains(choice) ? "checkmark.circle.fill" : "circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, 4)
            }
            Button {
                answer(QuestionRequest.multiAnswer(request.choices.filter(picks.contains)))
            } label: {
                Text(picks.isEmpty ? "Pick one or more" : "Send \(picks.count) picked").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(picks.isEmpty)
        }
    }
}

struct SettingsView: View {
    @Bindable var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var testResult: String?
    @State private var testing = false
    @State private var relayURL = Push.relayURL
    @State private var relayKey = Push.relayKey
    @State private var pushStatus = Push.status
    @State private var pushTestResult: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Server URL", text: $settings.baseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("API key", text: $settings.apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Hermes server")
                } footer: {
                    Text("The Simulator reaches the Mac at http://127.0.0.1:8642. On the phone, use the tailnet HTTPS address from tailscale serve. The key is API_SERVER_KEY in ~/.hermes/.env and stays in this device's Keychain.")
                }
                Section {
                    Button(testing ? "Testing…" : "Test connection") { Task { await test() } }
                        .disabled(testing)
                    if let testResult {
                        Text(testResult).font(.footnote)
                    }
                }
                Section {
                    TextField("Relay URL", text: $relayURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Relay key", text: $relayKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    LabeledContent("Status") { Text(pushStatus).font(.footnote).multilineTextAlignment(.trailing) }
                    Button("Save and register") {
                        Push.relayURL = relayURL.trimmingCharacters(in: .whitespaces)
                        Push.relayKey = relayKey.trimmingCharacters(in: .whitespaces)
                        Push.requestPermissionAndRegister()
                        Task { await Push.registerWithRelay(); pushStatus = Push.status }
                    }
                    Button("Send test notification") {
                        Task { pushTestResult = await Push.sendTest() }
                    }
                    .disabled(!Push.configured)
                    if let pushTestResult {
                        Text(pushTestResult).font(.footnote)
                    }
                } header: {
                    Text("Notifications")
                } footer: {
                    Text("The push relay runs on a machine that stays on when the Mac sleeps. A setup code from the Mac fills these in. Each Hermes profile has its own relay key.")
                }
            }
            .task {
                await Push.registerWithRelay()
                pushStatus = Push.status
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }

    private func test() async {
        testing = true
        defer { testing = false }
        do {
            let caps = try await settings.client().capabilities()
            let runs = caps["features"]?["run_events_sse"]?.bool ?? false
            testResult = runs ? "Connected. Streaming runs supported." : "Connected, but this Hermes does not offer streaming runs."
        } catch {
            testResult = error.localizedDescription
        }
    }
}
