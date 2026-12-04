import SwiftUI

@main
struct CCRemoteApp: App {
    @State private var client = BridgeClient()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(client)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onAppear {
                    #if DEBUG
                    if ProcessInfo.processInfo.environment["CCR_DEMO"] != nil { return }
                    #endif
                    Notifier.shared.setup(client: client)
                    client.connect()
                }
                .onOpenURL { url in
                    // ccremote://session/<id>?mac=<cert prefix>  (from ntfy notification taps)
                    guard url.host() == "session", let id = url.pathComponents.dropFirst().first else { return }
                    let mac = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                        .queryItems?.first { $0.name == "mac" }?.value
                    if let mac, let target = client.pairings.first(where: { $0.fingerprint.hasPrefix(mac) }),
                       target.id != client.pairing?.id {
                        client.switchTo(target.id)
                    }
                    client.openSessionId = id
                }
        }
        .onChange(of: phase) { _, now in
            switch now {
            case .active:
                client.enterForeground()
                UNUserNotificationCenterBadgeReset.reset()
            case .background:
                client.enterBackground()
            default: break
            }
        }
    }
}

import UserNotifications
enum UNUserNotificationCenterBadgeReset {
    static func reset() {
        UNUserNotificationCenter.current().setBadgeCount(0) { _ in }
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }
}

struct RootView: View {
    @Environment(BridgeClient.self) private var client
    var body: some View {
        ZStack(alignment: .top) {
            AppBackground()
            #if DEBUG
            if ProcessInfo.processInfo.environment["CCR_DEMO"] == "questions" {
                QuestionDemoView()
            } else if ProcessInfo.processInfo.environment["CCR_DEMO"] == "table" {
                TableDemoView()
            } else if client.pairing == nil {
                PairingView()
                    .transition(.opacity)
            } else {
                SessionsView()
                    .transition(.opacity)
            }
            #else
            if client.pairing == nil {
                PairingView()
                    .transition(.opacity)
            } else {
                SessionsView()
                    .transition(.opacity)
            }
            #endif
            if client.pairing != nil, let prompt = client.passwordPrompt {
                PasswordGateView(prompt: prompt)
                    .transition(.opacity)
                    .zIndex(1)
            }
            ToastOverlay().zIndex(2)
        }
        .animation(.easeInOut, value: client.pairing == nil)
        .animation(.easeInOut, value: client.passwordPrompt == nil)
        .foregroundStyle(Theme.text)
    }
}

struct ToastOverlay: View {
    @Environment(BridgeClient.self) private var client
    var body: some View {
        if let t = client.toast {
            HStack(spacing: 10) {
                Image(systemName: t.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(t.isError ? Theme.red : Theme.green)
                Text(t.text).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .glassEffect(.clear, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
            .id(t.id)
            .task(id: t.id) {
                try? await Task.sleep(for: .seconds(t.text.count > 60 ? 5 : 2.2))
                withAnimation { if client.toast?.id == t.id { client.toast = nil } }
            }
            .onTapGesture { withAnimation { client.toast = nil } }
        }
    }
}
