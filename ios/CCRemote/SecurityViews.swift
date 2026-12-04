import SwiftUI

/// Shown over everything when the Mac asks for the two-step password (after suspicious attempts,
/// the first time from outside the Wi-Fi, and every few days as a routine check).
struct PasswordGateView: View {
    @Environment(BridgeClient.self) private var client
    let prompt: BridgeClient.PasswordPrompt
    @State private var password = ""
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            AppBackground()
            ScrollView {
                VStack(spacing: 22) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 54))
                        .foregroundStyle(Theme.accent)
                        .padding(.top, 70)
                    VStack(spacing: 8) {
                        Text("Two-step password").font(.title2.weight(.bold))
                        Text(client.pairing?.macName ?? "Your Mac").font(.subheadline).foregroundStyle(Theme.secondary)
                    }
                    Text(prompt.reason)
                        .font(.body).multilineTextAlignment(.center)
                        .foregroundStyle(Theme.text.opacity(0.9))
                        .padding(.horizontal, 8)

                    VStack(alignment: .leading, spacing: 12) {
                        SecureField("Password", text: $password)
                            .textContentType(.password)
                            .focused($focused)
                            .submitLabel(.go)
                            .onSubmit(submit)
                            .padding(16)
                            .glassPanel(cornerRadius: 18, tint: prompt.error != nil ? Theme.red.opacity(0.3) : nil)
                        if let error = prompt.error {
                            Label(error, systemImage: "exclamationmark.circle.fill")
                                .font(.subheadline).foregroundStyle(Theme.red)
                        }
                        if let until = prompt.lockedUntil, until > Date() {
                            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                let left = max(0, Int(until.timeIntervalSince(ctx.date)))
                                Text(left > 0 ? "Locked. Try again in \(left / 60):\(String(format: "%02d", left % 60))." : "You can try again now.")
                                    .font(.subheadline.monospacedDigit()).foregroundStyle(Theme.amber)
                            }
                        }
                        Button(action: submit) {
                            HStack {
                                if client.passwordBusy { ProgressView().tint(.white) }
                                Text(client.passwordBusy ? "Checking…" : "Unlock")
                            }
                        }
                        .buttonStyle(PrimaryButtonStyle())
                        .disabled(password.isEmpty || client.passwordBusy)
                        .opacity(password.isEmpty ? 0.5 : 1)
                    }
                    .padding(.top, 6)

                    Text("Forgot it? On the Mac, run **ccr password** to set a new one.")
                        .font(.footnote).foregroundStyle(Theme.secondary)
                        .multilineTextAlignment(.center)

                    if client.pairings.count > 1 {
                        Menu {
                            ForEach(client.pairings.filter { $0.id != client.pairing?.id }) { m in
                                Button(m.macName) { client.switchTo(m.id) }
                            }
                        } label: {
                            Label("Use another Mac", systemImage: "laptopcomputer").font(.subheadline.weight(.medium))
                        }
                    }
                }
                .padding(.horizontal, 28)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .foregroundStyle(Theme.text)
        .onAppear { focused = true }
        .onChange(of: prompt.error) { _, error in if error != nil { password = "" } }
    }

    private func submit() {
        guard !password.isEmpty, !client.passwordBusy else { return }
        client.submitPassword(password)
    }
}

/// Set, change or turn off the two-step password (from Settings, or offered right after pairing).
struct PasswordSetupView: View {
    @Environment(BridgeClient.self) private var client
    @Environment(\.dismiss) private var dismiss
    var offered = false
    @State private var current = ""
    @State private var new = ""
    @State private var again = ""
    @State private var busy = false
    @State private var error: String?
    @State private var confirmOff = false

    private var isSet: Bool { client.passwordSet }
    private var valid: Bool { new.count >= 6 && new == again && (!isSet || !current.isEmpty) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Image(systemName: "lock.shield.fill").font(.largeTitle).foregroundStyle(Theme.accent)
                        Text(isSet ? "Change your two-step password" : "Add a two-step password")
                            .font(.title3.weight(.bold))
                        Text("Like WhatsApp's two-step PIN. \(client.pairing?.macName ?? "Your Mac") asks for it now and then: every few days at a random time, the first time this iPhone connects over mobile data, and whenever someone has tried wrong pairing codes or passwords. Pairing over mobile data needs it every time.")
                            .font(.subheadline).foregroundStyle(Theme.secondary)
                    }
                    .padding(.vertical, 6)
                    .listRowBackground(Color.clear)
                }

                Section {
                    if isSet {
                        SecureField("Current password", text: $current).textContentType(.password)
                    }
                    SecureField("New password (6 or more characters)", text: $new).textContentType(.newPassword)
                    SecureField("New password again", text: $again).textContentType(.newPassword)
                } footer: {
                    if !again.isEmpty && new != again {
                        Text("The two new passwords don't match.").foregroundStyle(Theme.red)
                    } else {
                        Text("Stored on the Mac only as a salted hash. Forgot it? On the Mac, run ccr password to set a new one.")
                    }
                }

                if let error {
                    Section { Label(error, systemImage: "exclamationmark.circle.fill").foregroundStyle(Theme.red) }
                }

                Section {
                    Button {
                        Task { await save(new) }
                    } label: {
                        HStack {
                            if busy { ProgressView() }
                            Text(isSet ? "Change password" : "Turn on")
                        }
                    }
                    .disabled(!valid || busy)
                    if isSet {
                        Button("Turn off two-step password", role: .destructive) { confirmOff = true }
                            .disabled(current.isEmpty || busy)
                    }
                } footer: {
                    if isSet { Text("To turn it off, enter the current password above first.") }
                }
            }
            .scrollContentBackground(.hidden)
            .appBackground()
            .navigationTitle("Two-step password")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(offered ? "Not now" : "Cancel") { dismiss() } }
            }
            .confirmationDialog("Turn off the two-step password?", isPresented: $confirmOff, titleVisibility: .visible) {
                Button("Turn off", role: .destructive) { Task { await save(nil) } }
            } message: {
                Text("Phones won't be asked for it any more, and pairing over mobile data stops working.")
            }
        }
    }

    private func save(_ password: String?) async {
        busy = true
        error = nil
        let result = await client.setPassword(current: isSet ? current : nil, new: password)
        busy = false
        if let result {
            error = result
            UINotificationFeedbackGenerator().notificationOccurred(.error)
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            client.offerPasswordSetup = false
            dismiss()
        }
    }
}
