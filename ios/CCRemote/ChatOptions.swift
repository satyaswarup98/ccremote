import SwiftUI

/// Model, mode and effort pickers, shared by New chat and each chat's settings.
struct ChatOptionsSection: View {
    @Binding var settings: ChatSettings
    let models: [ModelChoice]

    static let modes: [(String, String)] = [("auto", "Auto"), ("plan", "Plan"), ("acceptEdits", "Accept edits"), ("manual", "Ask every time")]
    static let efforts: [(String, String)] = [("low", "Low"), ("medium", "Medium"), ("high", "High"), ("xhigh", "Extra high"), ("max", "Max")]

    var body: some View {
        Section {
            Picker("Model", selection: $settings.model) {
                Text("Mac's default").tag(String?.none)
                ForEach(models) { m in Text(m.label).tag(String?.some(m.id)) }
            }
            Picker("Mode", selection: $settings.mode) {
                Text("Mac's default").tag(String?.none)
                ForEach(Self.modes, id: \.0) { Text($0.1).tag(String?.some($0.0)) }
            }
            Picker("Effort", selection: $settings.effort) {
                Text("Mac's default").tag(String?.none)
                ForEach(Self.efforts, id: \.0) { Text($0.1).tag(String?.some($0.0)) }
            }
        } header: {
            Text("Claude")
        } footer: {
            Text("Auto: Claude asks only before risky actions. Plan: it plans first and asks you to approve the plan. Accept edits: file edits go ahead, other actions ask. Higher effort thinks longer: slower, often better on hard tasks.")
        }
    }
}

/// The gear on a chat page: change that chat's model, mode and effort.
struct ChatSettingsSheet: View {
    @Environment(BridgeClient.self) private var client
    @Environment(\.dismiss) private var dismiss
    let session: SessionInfo
    @State private var settings: ChatSettings

    init(session: SessionInfo) {
        self.session = session
        _settings = State(initialValue: session.settings ?? .init())
    }

    var body: some View {
        NavigationStack {
            List {
                ChatOptionsSection(settings: $settings, models: client.modelChoices)
                Section {
                } footer: {
                    Text(session.isVSCode
                         ? "These apply when the phone runs this chat on the Mac (your messages while the Mac is locked or idle). While you type in VS Code, its own model and mode picker is used."
                         : "Used from your next message in this chat.")
                }
            }
            .scrollContentBackground(.hidden)
            .appBackground()
            .navigationTitle("Chat settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { client.saveSettings(settings, for: session.id); dismiss() }
                        .fontWeight(.semibold)
                        .disabled(client.connection != .connected)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
