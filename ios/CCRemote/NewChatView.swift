import SwiftUI

/// Start a new Claude chat in a folder on the Mac. It runs in the background there, like other
/// chats started from the phone, and opens here as soon as it starts.
struct NewChatView: View {
    @Environment(BridgeClient.self) private var client
    @Environment(\.dismiss) private var dismiss
    @State var folder: String?
    @State private var text = ""
    @State private var settings = ChatSettings()
    @FocusState private var focused: Bool

    // Folders of the chats on screen first (most recent first), then the Mac's other recent folders.
    private var folders: [String] {
        var out: [String] = []
        for s in client.sessions { if let c = s.cwd, !out.contains(c) { out.append(c) } }
        for d in client.recentDirs where !out.contains(d) { out.append(d) }
        return out
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Message") {
                    TextField("What should Claude do?", text: $text, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($focused)
                }
                ChatOptionsSection(settings: $settings, models: client.modelChoices)
                Section {
                    if folders.isEmpty {
                        HStack { ProgressView(); Text("Loading folders…").foregroundStyle(Theme.secondary) }
                    }
                    ForEach(folders, id: \.self) { f in
                        Button { folder = f } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text((f as NSString).lastPathComponent).foregroundStyle(Theme.text)
                                    Text(f.replacingOccurrences(of: "/Users/[^/]+", with: "~", options: .regularExpression))
                                        .font(.caption.monospaced()).foregroundStyle(Theme.secondary).lineLimit(1)
                                }
                                Spacer()
                                if folder == f { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent) }
                            }
                        }
                    }
                } header: {
                    Text("Folder on the Mac")
                } footer: {
                    Text("Runs in the background on the Mac. Approvals and questions come to this iPhone. Later you can also open it in VS Code from Claude Code's past conversations.")
                }
            }
            .scrollContentBackground(.hidden)
            .appBackground()
            .navigationTitle("New chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") {
                        guard let folder else { return }
                        client.newSession(cwd: folder, text: text.trimmingCharacters(in: .whitespacesAndNewlines), settings: settings)
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(folder == nil || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || client.connection != .connected)
                }
            }
            .onAppear {
                client.loadRecentDirs()
                if folder == nil { folder = folders.first }
                focused = true
            }
            .onChange(of: folders) { _, list in if folder == nil { folder = list.first } }
        }
    }
}
