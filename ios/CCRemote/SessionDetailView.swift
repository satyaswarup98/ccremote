import SwiftUI
import PhotosUI

struct SessionDetailView: View {
    let sessionId: String
    @Environment(BridgeClient.self) private var client
    @State private var tab = Tab.chat
    @State private var draft = ""
    @State private var activeRequest: PendingRequest?
    @State private var showSettings = false
    @AppStorage("terminalFontSize") private var fontSize: Double = 9.5
    @FocusState private var composerFocused: Bool

    @State private var attachments: [Attachment] = []
    @State private var files: [FileAttachment] = []
    @State private var attachOpen = false

    private func deliver(_ text: String, mode: BridgeClient.SendMode) {
        client.sendText(text, to: sessionId, mode: mode, images: attachments.map(\.jpeg), files: files)
        attachments = []
        files = []
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // Dictation can write its text back into the field after we clear it, so end editing first
        // (which stops dictation), clear, and clear again once the keyboard has settled.
        composerFocused = false
        hideKeyboard()
        draft = ""
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            if draft == text || text.hasPrefix(draft.trimmingCharacters(in: .whitespacesAndNewlines)) { draft = "" }
        }
    }

    enum Tab { case chat, terminal }

    private var session: SessionInfo? { client.session(sessionId) }

    var body: some View {
        VStack(spacing: 0) {
            if let s = session {
                if s.hasMirror {
                    Picker("", selection: $tab) {
                        Text("Chat").tag(Tab.chat)
                        Text("Terminal").tag(Tab.terminal)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16).padding(.bottom, 8)
                }
                ForEach(client.pending(for: sessionId)) { req in
                    Button { activeRequest = req } label: { PendingRow(req: req) }
                        .buttonStyle(.plain).padding(.horizontal, 16).padding(.bottom, 8)
                }
                if tab == .terminal && s.hasMirror {
                    TerminalMirror(text: client.screen, fontSize: fontSize)
                    KeyBar(sessionId: sessionId, fontSize: $fontSize)
                } else {
                    ChatTranscript(items: client.items, session: s)
                        .overlay {
                            // Behind the + pop-up: dim the chat; tapping it closes the pop-up.
                            if attachOpen {
                                Color.black.opacity(0.4)
                                    .contentShape(Rectangle())
                                    .onTapGesture { attachOpen = false }
                                    .transition(.opacity)
                            }
                        }
                        .animation(.easeOut(duration: 0.2), value: attachOpen)
                }
                Composer(session: s, draft: $draft, attachments: $attachments, files: $files, attachOpen: $attachOpen, focused: $composerFocused) {
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty || !attachments.isEmpty || !files.isEmpty else { return }
                    // The Mac decides: reply to a waiting turn, type into the terminal or VS Code, or queue.
                    deliver(text, mode: .auto)
                }
            } else {
                ContentUnavailableView("Session not found", systemImage: "questionmark.folder",
                                       description: Text("It may have ended, or the bridge restarted."))
            }
        }
        .appBackground()
        .navigationTitle(session?.project ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let s = session {
                ToolbarItem(placement: .principal) { SessionTitle(session: s) }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 16) {
                        if s.status == .working || s.status.needsYou {
                            Button { client.stop(s.id) } label: {
                                Image(systemName: s.stopping == true ? "stop.circle" : "stop.circle.fill")
                                    .foregroundStyle(Theme.red)
                            }
                            .disabled(s.stopping == true)
                            .accessibilityLabel("Stop")
                        }
                        Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                            .accessibilityLabel("Chat settings")
                    }
                }
                if s.queued > 0 {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Clear \(s.queued) queued", role: .destructive) { client.clearQueue(s.id) }
                        } label: { Image(systemName: "tray.full").foregroundStyle(Theme.amber) }
                    }
                }
            }
        }
        .onAppear {
            client.subscribe(sessionId)
            if session?.hasMirror == true && session?.isVSCode == false { tab = .terminal }
        }
        .onDisappear { client.unsubscribe(sessionId) }
        .sheet(item: $activeRequest) { req in RequestSheet(request: req) }
        .sheet(isPresented: $showSettings) { if let s = session { ChatSettingsSheet(session: s) } }
    }
}

/// The session's name with a readable status line under it, centred in the navigation bar.
struct SessionTitle: View {
    let session: SessionInfo

    var body: some View {
        VStack(spacing: 1) {
            Text(session.displayTitle)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
            HStack(spacing: 5) {
                Circle().fill(Theme.color(for: session.status)).frame(width: 6, height: 6)
                    .modifier(Pulse(active: session.status == .working || session.status.needsYou))
                Text(detail).lineLimit(1)
            }
            .font(.caption2)
            .foregroundStyle(Theme.secondary)
        }
        .frame(maxWidth: 260)
        .accessibilityElement(children: .combine)
    }

    private var detail: String {
        var parts = [session.project, Self.statusText(session.status)]
        if let mode = session.permissionMode, mode != "default" { parts.append(Self.modeText(mode)) }
        if session.queued > 0 { parts.append("\(session.queued) queued") }
        return parts.joined(separator: " · ")
    }

    static func statusText(_ s: SessionStatus) -> String {
        switch s {
        case .working: "Working"
        case .idle: "Idle"
        case .ended: "Ended"
        case .needsPermission: "Needs your approval"
        case .needsAnswer: "Has a question"
        case .waitingInput: "Waiting for your reply"
        case .unknown: ""
        }
    }

    static func modeText(_ mode: String) -> String {
        switch mode {
        case "auto": "Auto mode"
        case "plan": "Plan mode"
        case "acceptEdits": "Accepting edits"
        case "bypassPermissions": "Bypassing permissions"
        case "dontAsk": "Don't ask"
        default: mode
        }
    }
}

// MARK: Chat

struct ChatTranscript: View {
    let items: [TranscriptItem]
    let session: SessionInfo
    @Environment(BridgeClient.self) private var client
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var nearBottom = true

    private var results: [String: TranscriptItem] {
        Dictionary(items.filter { $0.kind == "result" }.compactMap { i in i.toolUseId.map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
    }

    private enum Row: Identifiable {
        case item(TranscriptItem)
        case outgoing(BridgeClient.Outgoing)
        var id: String { switch self { case .item(let i): "i-\(i.id)"; case .outgoing(let o): "o-\(o.id)" } }
    }

    // Your messages that aren't in the chat yet sit where you sent them, so Claude's reply comes after them.
    private var rows: [Row] {
        var pending = client.outgoing(for: session.id).sorted { $0.at < $1.at }
        var out: [Row] = []
        for item in items where item.kind != "result" {
            if let d = item.date {
                while let first = pending.first, first.at <= d { out.append(.outgoing(first)); pending.removeFirst() }
            }
            out.append(.item(item))
        }
        out.append(contentsOf: pending.map { .outgoing($0) })
        return out
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if items.isEmpty {
                    if client.itemsLoaded {
                        Text("No messages yet").font(.subheadline).foregroundStyle(Theme.secondary)
                            .padding(.top, 30).frame(maxWidth: .infinity)
                    } else {
                        ChatLoading()
                    }
                }
                let res = results
                ForEach(rows) { row in
                    switch row {
                    case .item(let item):
                        switch item.kind {
                        case "user": UserBubble(text: item.text ?? "", fromPhone: item.fromPhone ?? false)
                        case "assistant": AssistantBlock(text: item.text ?? "", showActions: true)
                        case "tool": ToolRow(item: item, result: item.toolUseId.flatMap { res[$0] })
                        default: EmptyView()
                        }
                    case .outgoing(let o):
                        OutgoingBubble(item: o)
                    }
                }
                if session.status == .working {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(session.activity ?? "Working…").font(.caption.monospaced()).foregroundStyle(Theme.secondary).lineLimit(1)
                    }
                    .padding(.leading, 4)
                }
                Color.clear.frame(height: 1)
            }
            .padding(.horizontal, 20).padding(.vertical, 16)
        }
        // Showing the copy from last time while the latest loads.
        .overlay(alignment: .top) {
            if !client.itemsLoaded && !items.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text(client.connection == .connected ? "Loading latest…" : "Connecting…").font(.caption.weight(.medium))
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .glassEffect(.clear, in: Capsule())
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: client.itemsLoaded)
        .scrollPosition($position)
        .defaultScrollAnchor(.bottom)
        // Follow new replies only while you're at the bottom; scrolling up to read isn't interrupted.
        .onScrollGeometryChange(for: Bool.self) { g in
            g.contentOffset.y + g.containerSize.height >= g.contentSize.height - 140
        } action: { _, isNear in nearBottom = isNear }
        .scrollDismissesKeyboard(.interactively)
        .onTapGesture { hideKeyboard() }
        .onChange(of: items.count) { old, new in
            // First load of a chat (or a reload): always land at the bottom, after the layout settles.
            if old == 0 || new < old { jumpToBottom(settle: true) } else if nearBottom { jumpToBottom() }
        }
        .onChange(of: items.last?.text) { _, _ in if nearBottom { jumpToBottom() } }
        .onChange(of: client.outgoing(for: session.id).count) { _, _ in jumpToBottom() }
        .onChange(of: session.status) { _, _ in if nearBottom { jumpToBottom() } }
        .onAppear { jumpToBottom(settle: true) }
    }

    private func jumpToBottom(settle: Bool = false) {
        withAnimation(.snappy) { position.scrollTo(edge: .bottom) }
        guard settle else { return }
        // Long chats lay out in stages; repeat once things have measured.
        for delay in [0.15, 0.45] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { position.scrollTo(edge: .bottom) }
        }
    }
}

struct UserBubble: View {
    let text: String
    var fromPhone = false
    var body: some View {
        let parts = AttachedImageText.split(text)
        HStack {
            Spacer(minLength: 50)
            VStack(alignment: .trailing, spacing: 4) {
                if parts.images > 0 {
                    Label(parts.images == 1 ? "1 image" : "\(parts.images) images", systemImage: "photo")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .glassPanel(cornerRadius: 14, tint: Theme.accent.opacity(0.25))
                }
                ForEach(Array(parts.files.enumerated()), id: \.offset) { _, name in
                    Label(name, systemImage: FileAttachment(name: name, data: Data()).icon)
                        .font(.caption.weight(.semibold)).lineLimit(1)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .glassPanel(cornerRadius: 14, tint: Theme.accent.opacity(0.25))
                }
                Text(parts.text)
                    .font(.subheadline)
                    .textSelection(.enabled)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .glassPanel(cornerRadius: 22, tint: Theme.accent.opacity(0.35))
                if fromPhone {
                    Label("sent from phone", systemImage: "iphone")
                        .font(.caption2).foregroundStyle(Theme.secondary)
                }
            }
        }
    }
}

/// Your message, shown the moment you send it, with what happened to it underneath.
struct OutgoingBubble: View {
    let item: BridgeClient.Outgoing
    @Environment(BridgeClient.self) private var client

    var body: some View {
        HStack {
            Spacer(minLength: 50)
            VStack(alignment: .trailing, spacing: 5) {
                if !item.images.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(Array(item.images.enumerated()), id: \.offset) { _, data in
                            if let img = UIImage(data: data) {
                                Image(uiImage: img).resizable().scaledToFill()
                                    .frame(width: 84, height: 84)
                                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                        }
                    }
                }
                ForEach(item.files ?? []) { f in
                    Label(f.name, systemImage: f.icon)
                        .font(.caption.weight(.semibold)).lineLimit(1)
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .glassPanel(cornerRadius: 14, tint: Theme.accent.opacity(0.25))
                }
                Text(item.text)
                    .font(.subheadline)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .glassPanel(cornerRadius: 22, tint: Theme.accent.opacity(item.status == .failed ? 0.15 : 0.35))
                    .opacity(item.status == .sending ? 0.75 : 1)
                status
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch item.status {
        case .sending:
            HStack(spacing: 12) {
                HStack(spacing: 5) { ProgressView().controlSize(.mini); Text(item.lastTry == nil ? "Waiting for connection…" : "Sending…") }.foregroundStyle(Theme.secondary)
                copyButton
            }
            .font(.caption2)
        case .sent:
            HStack(spacing: 12) {
                Label("Sent", systemImage: "checkmark").foregroundStyle(Theme.secondary)
                copyButton
            }
            .font(.caption2)
        case .queued:
            VStack(alignment: .trailing, spacing: 4) {
                Label(item.note ?? "Queued", systemImage: "clock").font(.caption2).foregroundStyle(Theme.amber)
                    .multilineTextAlignment(.trailing)
                copyButton.font(.caption.weight(.semibold))
            }
        case .failed:
            VStack(alignment: .trailing, spacing: 4) {
                if let n = item.note { Text(n).font(.caption2).foregroundStyle(Theme.red).multilineTextAlignment(.trailing) }
                HStack(spacing: 14) {
                    Button("Dismiss") { client.dismissOutgoing(item) }.foregroundStyle(Theme.secondary)
                    copyButton
                    Button { client.retry(item) } label: { Label("Retry", systemImage: "arrow.clockwise") }.foregroundStyle(Theme.accent)
                }
                .font(.caption.weight(.semibold))
            }
        }
    }

    // On every message you send: copy it to paste on the Mac yourself if needed (Universal Clipboard).
    @State private var copied = false
    private var copyButton: some View {
        Button {
            UIPasteboard.general.string = item.text
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            withAnimation { copied = true }
            Task { try? await Task.sleep(for: .seconds(1.6)); withAnimation { copied = false } }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .foregroundStyle(copied ? Theme.green : Theme.text)
    }
}

struct AssistantBlock: View {
    let text: String
    var showActions = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MarkdownView(text: text)
            if showActions { ReplyActions(markdown: text) }
        }
    }
}

struct ToolRow: View {
    let item: TranscriptItem
    let result: TranscriptItem?
    @State private var expanded = false

    private var icon: String {
        switch item.name {
        case "Bash": "terminal"
        case "Read": "doc.text"
        case "Edit", "Write", "NotebookEdit": "pencil"
        case "Grep", "Glob": "magnifyingglass"
        case "WebFetch", "WebSearch": "globe"
        case "Agent", "Task": "person.2"
        case "AskUserQuestion": "questionmark.bubble"
        case "TodoWrite": "checklist"
        default: "wrench.and.screwdriver"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon).font(.caption).frame(width: 16)
                    Text(item.name ?? "Tool").font(.caption.weight(.semibold))
                    Text(item.summary ?? "").font(.caption.monospaced()).lineLimit(1).foregroundStyle(Theme.secondary)
                    Spacer(minLength: 4)
                    if result?.isError == true {
                        Image(systemName: "xmark.octagon.fill").font(.caption).foregroundStyle(Theme.red)
                    } else if result != nil {
                        Image(systemName: "checkmark").font(.caption2).foregroundStyle(Theme.green)
                    } else {
                        ProgressView().controlSize(.mini)
                    }
                }
                .foregroundStyle(Theme.text.opacity(0.8))
            }
            .buttonStyle(.plain)
            if expanded, let r = result?.text, !r.isEmpty {
                Text(r).font(.caption2.monospaced()).foregroundStyle(Theme.secondary).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.terminalBackground, in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .glassPanel(cornerRadius: 16)
    }
}

// MARK: Terminal

struct TerminalMirror: View {
    let text: String
    let fontSize: Double

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(text.isEmpty ? AttributedString("Connecting to terminal…") : ANSI.render(text, fontSize: fontSize))
                        .font(.system(size: fontSize, design: .monospaced))
                        .lineSpacing(1)
                        .fixedSize()
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
            }
            .defaultScrollAnchor(.bottomLeading)
            .scrollDismissesKeyboard(.interactively)
            .onTapGesture { hideKeyboard() }
            .background(Theme.terminalBackground)
            .onChange(of: text) { _, _ in proxy.scrollTo("end", anchor: .bottomLeading) }
        }
    }
}

struct KeyBar: View {
    let sessionId: String
    @Binding var fontSize: Double
    @Environment(BridgeClient.self) private var client

    private let keys: [(label: String, key: String)] = [
        ("esc", "esc"), ("1", "1"), ("2", "2"), ("3", "3"), ("↑", "up"), ("↓", "down"),
        ("⏎", "enter"), ("⇧⇥", "btab"), ("tab", "tab"), ("⌃C", "ctrlc"),
    ]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(keys, id: \.key) { k in
                    Button {
                        client.sendKeys([k.key], to: sessionId)
                        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                    } label: {
                        Text(k.label).font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .frame(minWidth: 38, minHeight: 34)
                            .glassEffect(.clear.interactive(), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                Divider().frame(height: 24)
                Button { fontSize = max(6, fontSize - 1) } label: { Image(systemName: "textformat.size.smaller").frame(width: 34, height: 34) }
                Button { fontSize = min(16, fontSize + 1) } label: { Image(systemName: "textformat.size.larger").frame(width: 34, height: 34) }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
    }
}

// MARK: Composer

struct Composer: View {
    let session: SessionInfo
    @Binding var draft: String
    @Binding var attachments: [Attachment]
    @Binding var files: [FileAttachment]
    /// The + pop-up is open (the chat behind it is dimmed by the page).
    @Binding var attachOpen: Bool
    var focused: FocusState<Bool>.Binding
    let send: () -> Void
    @Environment(BridgeClient.self) private var client
    @State private var voice = VoiceInput()
    @State private var showFiles = false
    @State private var showLibrary = false
    @State private var showCamera = false
    @State private var picked: [PhotosPickerItem] = []

    private var ended: Bool { session.status == .ended }

    private var canSend: Bool {
        !ended && (!draft.trimmingCharacters(in: .whitespaces).isEmpty || !attachments.isEmpty || !files.isEmpty)
    }

    private var hint: String {
        if session.status == .ended { return "Session ended" }
        if session.holdingForPhone { return "Reply to Claude…" }
        if session.hasMirror { return "Type into the terminal…" }
        if session.status == .working { return "Message Claude (it reads it at its next step)…" }
        if session.entrypoint == "phone" { return "Message Claude…" }
        if session.isVSCode { return "Message Claude (sent into VS Code)…" }
        return "Message Claude…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !attachments.isEmpty || !files.isEmpty { AttachmentStrip(attachments: $attachments, files: $files).padding(.horizontal, 16) }
            GlassEffectContainer(spacing: 10) {
                HStack(alignment: .bottom, spacing: 10) {
                    inputBox
                    if canSend {
                        Button {
                            if voice.isActive { voice.abort() }
                            attachOpen = false
                            send()
                        } label: {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 17, weight: .bold))
                                .frame(width: 46, height: 46)
                                .foregroundStyle(.white)
                                .glassEffect(.clear.tint(Theme.accent.opacity(0.9)).interactive(), in: Circle())
                        }
                        .accessibilityLabel("Send")
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 12)
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.75), value: canSend)
        .animation(.snappy, value: focused.wrappedValue)
        .animation(.snappy, value: attachments.count + files.count)
        .animation(.spring(response: 0.42, dampingFraction: 0.78), value: voice.isListening)
        .fileImporter(isPresented: $showFiles, allowedContentTypes: FileAttachment.pickerTypes, allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            addFiles(urls)
        }
        .photosPicker(isPresented: $showLibrary, selection: $picked, maxSelectionCount: max(1, 4 - attachments.count), matching: .images)
        .onChange(of: picked) { _, items in
            guard !items.isEmpty else { return }
            Task {
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: data), let a = Attachment(img) {
                        attachments.append(a)
                    }
                }
                picked = []
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { img in if let a = Attachment(img) { attachments.append(a) } }.ignoresSafeArea()
        }
        // The words you speak land in the message as you go.
        .onChange(of: voice.transcript) { _, text in
            guard voice.isActive else { return }
            draft = voice.merged(with: text)
        }
        .onChange(of: focused.wrappedValue) { _, on in if on { attachOpen = false } }
        .onDisappear { voice.abort(); attachOpen = false }
    }

    // The box: + on the left, the text, the mic on the right. While recording it becomes the recording panel.
    private var inputBox: some View {
        Group {
            if voice.isListening {
                ListeningPanel(voice: voice, text: draft, cancel: {
                    UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                    draft = voice.base
                    voice.abort()
                }, done: {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    voice.finish()
                })
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            } else {
                HStack(alignment: .bottom, spacing: 2) {
                    plusButton
                    TextField(hint, text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .focused(focused)
                        .padding(.vertical, 10).padding(.horizontal, 4)
                        .disabled(ended)
                    micButton
                }
                .padding(5)
                .transition(.opacity)
            }
        }
        .glassEffect(session.holdingForPhone || voice.isListening
                     ? .clear.tint(Theme.accent.opacity(0.22)).interactive() : .clear.interactive(),
                     in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay(alignment: .topLeading) {
            if attachOpen && !voice.isActive {
                AttachPopup(
                    cameraAvailable: UIImagePickerController.isSourceTypeAvailable(.camera),
                    photosFull: attachments.count >= 4,
                    filesFull: files.count >= FileAttachment.maxFiles,
                    photos: { attachOpen = false; showLibrary = true },
                    camera: { attachOpen = false; showCamera = true },
                    files: { attachOpen = false; showFiles = true })
                .alignmentGuide(.top) { $0[.bottom] + 12 }
                .transition(.scale(scale: 0.3, anchor: .bottomLeading).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.72), value: attachOpen)
    }

    private var plusButton: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            focused.wrappedValue = false
            hideKeyboard()
            attachOpen.toggle()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 36, height: 36)
                .foregroundStyle(attachOpen ? Theme.accent : Theme.text)
                .background(Circle().fill(Theme.text.opacity(attachOpen ? 0.16 : 0.08)))
                .rotationEffect(.degrees(attachOpen ? 135 : 0))
                .animation(.spring(response: 0.4, dampingFraction: 0.6), value: attachOpen)
        }
        .disabled(ended)
        .accessibilityLabel("Attach")
    }

    private var micButton: some View {
        Button(action: startVoice) {
            Image(systemName: voice.state == .starting ? "ellipsis" : "mic.fill")
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 36, height: 36)
                .foregroundStyle(Theme.text)
                .background(Circle().fill(Theme.text.opacity(0.08)))
                .symbolEffect(.pulse, isActive: voice.state == .starting)
        }
        .disabled(ended || voice.state == .starting)
        .accessibilityLabel("Voice typing")
    }

    private func startVoice() {
        attachOpen = false
        focused.wrappedValue = false
        hideKeyboard()
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        voice.base = draft
        Task {
            await voice.start()
            if let message = voice.error {
                voice.error = nil
                client.toast = .init(text: message, isError: true)
            }
        }
    }
}

extension Composer {
    /// Reads the chosen documents. Anything too big, or past the limit, is skipped with a message.
    func addFiles(_ urls: [URL]) {
        var problems: [String] = []
        for url in urls {
            let name = url.lastPathComponent
            guard files.count < FileAttachment.maxFiles else { problems.append("only \(FileAttachment.maxFiles) files per message"); break }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > FileAttachment.maxFileBytes { problems.append("\(name) is over 10 MB"); continue }
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { problems.append("couldn't read \(name)"); continue }
            if files.reduce(0, { $0 + $1.data.count }) + data.count > FileAttachment.maxTotalBytes { problems.append("\(name) would make the message over 12 MB"); continue }
            files.append(FileAttachment(name: name, data: data))
        }
        if !problems.isEmpty {
            client.toast = .init(text: "Not attached: " + problems.joined(separator: "; ") + ".", isError: true)
        }
    }
}

// Resigns whichever text field is active (composer, deny reason, "Other…" answers).
@MainActor
func hideKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

struct KeyboardDismissToolbar: ViewModifier {
    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button { hideKeyboard() } label: { Image(systemName: "keyboard.chevron.compact.down") }
            }
        }
    }
}

/// First load of a chat: a spinner, what it's waiting for, and placeholder bubbles.
struct ChatLoading: View {
    @Environment(BridgeClient.self) private var client
    @State private var slow = false
    @State private var pulse = false

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 10) {
                ProgressView().controlSize(.large).tint(Theme.accent)
                Text(client.connection == .connected ? "Loading the conversation…" : "Connecting to \(client.pairing?.macName ?? "the Mac")…")
                    .font(.subheadline.weight(.medium))
                if slow {
                    Text("Taking a while on this network. It keeps trying.")
                        .font(.caption).foregroundStyle(Theme.secondary)
                }
            }
            .padding(.top, 24)
            VStack(spacing: 12) {
                placeholder(width: 0.55, trailing: true)
                placeholder(width: 0.85, trailing: false, lines: 3)
                placeholder(width: 0.4, trailing: true)
                placeholder(width: 0.75, trailing: false, lines: 2)
            }
            .opacity(pulse ? 0.35 : 0.8)
            .animation(.easeInOut(duration: 0.9).repeatForever(), value: pulse)
        }
        .frame(maxWidth: .infinity)
        .onAppear { pulse = true }
        .task {
            try? await Task.sleep(for: .seconds(5))
            slow = true
        }
    }

    private func placeholder(width: CGFloat, trailing: Bool, lines: Int = 1) -> some View {
        HStack {
            if trailing { Spacer(minLength: 0) }
            VStack(alignment: .leading, spacing: 7) {
                ForEach(0..<lines, id: \.self) { i in
                    Capsule().fill(Theme.text.opacity(0.14))
                        .frame(height: 10)
                        .frame(maxWidth: i == lines - 1 && lines > 1 ? 160 : .infinity)
                }
            }
            .padding(14)
            .containerRelativeFrame(.horizontal) { w, _ in w * width - 40 }
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.text.opacity(trailing ? 0.08 : 0.05)))
            if !trailing { Spacer(minLength: 0) }
        }
    }
}
