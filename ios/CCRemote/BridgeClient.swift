import Foundation
import Observation
import UIKit
import Network
import CryptoKit

@MainActor
@Observable
final class BridgeClient {
    enum Connection: Equatable { case disconnected, connecting, connected, failed(String) }

    private(set) var pairings: [Pairing]
    private(set) var activeId: String?
    var pairing: Pairing? { pairings.first { $0.id == activeId } ?? pairings.first }

    init() {
        let saved = PairingStore.load()
        pairings = saved.items
        activeId = saved.active
        outgoing = Self.loadOutgoing()
        // Moving between Wi-Fi and mobile data kills the socket; reconnect right away on the new network.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let kind = path.usesInterfaceType(.wifi) ? "wifi" : path.usesInterfaceType(.cellular) ? "cellular" : "other"
            Task { @MainActor in self?.networkChanged(satisfied: path.status == .satisfied, kind: kind) }
        }
        pathMonitor.start(queue: .main)
    }

    private let pathMonitor = NWPathMonitor()
    private var networkKind: String?
    private var candidateIndex = 0
    private var connectingHost: String?

    private func networkChanged(satisfied: Bool, kind: String) {
        let previous = networkKind
        networkKind = kind
        guard satisfied, wantConnection, !suspended, previous != nil, connection != .connecting else { return }
        // Replace a live connection only when the phone moved to another network; otherwise only retry a dead one.
        if connection == .connected && previous == kind { return }
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        candidateIndex = 0
        retry = 0
        connect()
    }

    // Last address that worked first, then every other address the Mac reported. On mobile data the
    // Mac's public IPv6 address comes first: its Wi-Fi addresses can't work there.
    private func candidates(_ p: Pairing) -> [String] {
        var out = [p.host]
        for h in p.hosts ?? [] where !out.contains(h) { out.append(h) }
        if networkKind == "cellular" {
            let internet = out.filter { $0.contains(":") }
            out = internet + out.filter { !$0.contains(":") }
        }
        return out
    }

    private func updateActive(_ change: (inout Pairing) -> Void) {
        guard let i = pairings.firstIndex(where: { $0.id == pairing?.id }) else { return }
        var p = pairings[i]
        change(&p)
        if p != pairings[i] { pairings[i] = p; persist() }
    }

    private func persist() {
        PairingStore.save(.init(active: pairing?.id, items: pairings))
    }
    private(set) var connection: Connection = .disconnected
    private(set) var state: BridgeState?
    private(set) var items: [TranscriptItem] = []
    /// False until the Mac has sent the open chat's history (the last copy is shown meanwhile).
    private(set) var itemsLoaded = false
    private var itemCache: [String: [TranscriptItem]] = [:]
    private(set) var screen: String = ""
    private(set) var recentDirs: [String] = []
    private(set) var notifications: [NotificationItem] = []
    // Messages sent from this phone, shown straight away and updated as the Mac reports back.
    private(set) var outgoing: [Outgoing] = []

    struct Outgoing: Identifiable, Equatable, Codable {
        enum Status: String, Codable { case sending, sent, queued, failed }
        let id: String
        let sessionId: String
        let text: String
        var status: Status
        var note: String?
        var images: [Data] = []
        var at = Date()
        var lastTry: Date? = nil   // last time it was actually handed to a live connection
    }

    // Messages are kept on the phone until they show up in the chat, so closing the app never loses one.
    private static var outgoingFile: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("outgoing-messages.json")
    }

    private func saveOutgoing() {
        let keep = outgoing.filter { Date().timeIntervalSince($0.at) < 7 * 86400 }.suffix(50)
        if let data = try? JSONEncoder().encode(Array(keep)) {
            try? data.write(to: Self.outgoingFile, options: [.atomic, .completeFileProtection])
        }
    }

    private static func loadOutgoing() -> [Outgoing] {
        guard let data = try? Data(contentsOf: outgoingFile),
              var items = try? JSONDecoder().decode([Outgoing].self, from: data) else { return [] }
        items = items.filter { Date().timeIntervalSince($0.at) < 7 * 86400 }
        // Still "sending" from before the app was closed: we can't know whether it arrived.
        for i in items.indices where items[i].status == .sending {
            items[i].status = .failed
            items[i].note = "Not confirmed: the app was closed before the Mac answered. Check the chat on the Mac, or retry."
        }
        return items
    }

    func outgoing(for sessionId: String) -> [Outgoing] { outgoing.filter { $0.sessionId == sessionId } }

    func retry(_ o: Outgoing) {
        guard let i = outgoing.firstIndex(where: { $0.id == o.id }) else { return }
        outgoing[i].status = .sending
        outgoing[i].note = nil
        outgoing[i].lastTry = connection == .connected ? Date() : nil
        saveOutgoing()
        guard connection == .connected else { if !suspended && socket == nil { connect() }; return }
        var m: [String: Any] = ["t": "send", "sessionId": o.sessionId, "text": o.text, "mode": "auto", "clientId": o.id]
        if !o.images.isEmpty { m["images"] = o.images.map { $0.base64EncodedString() } }
        send(m)
    }

    func dismissOutgoing(_ o: Outgoing) { outgoing.removeAll { $0.id == o.id }; saveOutgoing() }

    private static func norm(_ t: String) -> String {
        t.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // Once the message shows up in the chat itself, the local copy isn't needed any more.
    private func reconcileOutgoing(with newItems: [TranscriptItem], sessionId: String) {
        let arrived = newItems.filter { $0.kind == "user" }.map { Self.norm($0.text ?? "") }
        guard !arrived.isEmpty else { return }
        let before = outgoing.count
        outgoing.removeAll { o in
            o.sessionId == sessionId && arrived.contains { $0.contains(Self.norm(o.text).prefix(200)) }
        }
        if outgoing.count != before { saveOutgoing() }
    }
    private(set) var notificationsSeenAt: Double = 0
    var hasUnreadNotifications: Bool { (notifications.first?.at ?? 0) > notificationsSeenAt }
    var toast: Toast?
    // Set by notification taps / deep links; the session list navigates to it.
    var openSessionId: String?

    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let text: String
        let isError: Bool
    }

    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var subscribed: String?
    private var retry = 0
    private var wantConnection = false
    private var seenPending = Set<String>()
    private var needsFlush = false

    // MARK: Two-step password

    struct PasswordPrompt: Equatable {
        var reason: String
        var error: String?
        var lockedUntil: Date?
    }
    /// The Mac wants the two-step password before it sends anything (shown over everything).
    private(set) var passwordPrompt: PasswordPrompt?
    private(set) var passwordBusy = false
    /// Just paired: suggest setting a two-step password if the Mac has none.
    var offerPasswordSetup = false
    private var passwordReply: ((Bool, String?) -> Void)?

    var passwordSet: Bool { state?.security?.passwordSet ?? false }

    func submitPassword(_ password: String) {
        guard !password.isEmpty else { return }
        passwordBusy = true
        send(["t": "password", "password": password])
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            if self.passwordBusy {
                self.passwordBusy = false
                self.passwordPrompt?.error = "No answer from the Mac. Check the connection and try again."
            }
        }
    }

    /// Sets, changes (needs `current`) or turns off (`new == nil`) the password. Returns an error message.
    func setPassword(current: String?, new: String?) async -> String? {
        guard connection == .connected else { return "Not connected to the Mac." }
        return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
            var done = false
            let reply: (Bool, String?) -> Void = { ok, error in
                guard !done else { return }
                done = true
                c.resume(returning: ok ? nil : (error ?? "The Mac didn't accept it."))
            }
            passwordReply = reply
            var m: [String: Any] = ["t": "setPassword"]
            if let current { m["current"] = current }
            if let new { m["password"] = new }
            send(m)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(12))
                reply(false, "No answer from the Mac. Try again.")
            }
        }
    }

    // MARK: Finding the Mac from mobile data

    private var lastAddressLookup = Date.distantPast

    /// The Mac leaves its current public address on ntfy, encrypted with a key derived from its
    /// certificate fingerprint (which only paired phones know). Returns true if it found a new address.
    private func lookUpAddress() async -> Bool {
        guard let p = pairing, let topic = p.ntfyTopic, Date().timeIntervalSince(lastAddressLookup) > 60 else { return false }
        lastAddressLookup = Date()
        let server = p.ntfyServer ?? "https://ntfy.sh"
        guard let url = URL(string: "\(server)/\(topic)-where/json?poll=1&since=12h") else { return false }
        guard let (data, _) = try? await URLSession.shared.data(from: url) else { return false }
        let key = SymmetricKey(data: SHA256.hash(data: Data("ccremote-where:\(p.fingerprint)".utf8)))
        struct Where: Decodable { let hosts: [String]; let port: Int }
        var found: Where?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let msg = obj["message"] as? String, let sealed = Data(base64Encoded: msg),
                  let box = try? AES.GCM.SealedBox(combined: sealed),
                  let plain = try? AES.GCM.open(box, using: key),
                  let w = try? JSONDecoder().decode(Where.self, from: plain) else { continue }
            found = w   // the newest one wins
        }
        guard let w = found, pairing?.id == p.id else { return false }
        let known = Set(p.hosts ?? [])
        let fresh = w.hosts.filter { !known.contains($0) }
        guard !fresh.isEmpty else { return false }
        updateActive { $0.hosts = fresh + ($0.hosts ?? []).filter { !$0.contains(":") } }
        return true
    }

    var sessions: [SessionInfo] { state?.sessions ?? [] }
    var pending: [PendingRequest] { state?.pending ?? [] }
    func pending(for sessionId: String) -> [PendingRequest] { pending.filter { $0.sessionId == sessionId } }
    func session(_ id: String) -> SessionInfo? { sessions.first { $0.id == id } }

    // MARK: Pairing

    func pair(host: String, port: Int, code: String, password: String? = nil) async throws {
        let delegate = PinningDelegate(expected: nil)
        let s = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { s.finishTasksAndInvalidate() }
        let base = "https://\(Self.urlHost(host)):\(port)"

        // First request only learns the certificate; the proof binds the code to it.
        var info = URLRequest(url: URL(string: "\(base)/info")!)
        info.timeoutInterval = 6
        let (infoData, _) = try await s.data(for: info)
        guard (try? JSONSerialization.jsonObject(with: infoData) as? [String: Any])?["app"] as? String == "ccremote",
              let fp = delegate.seenFingerprint else {
            throw PairError.message("That address isn't a CC Remote bridge.")
        }

        var req = URLRequest(url: URL(string: "\(base)/pair")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "proof": PairingProof.make(code: code, fingerprint: fp),
            "deviceName": UIDevice.current.name,
        ]
        if let password, !password.isEmpty { body["password"] = password }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await s.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if obj["needPassword"] as? Bool == true {
            throw PairError.needPassword(obj["error"] as? String ?? "This Mac asks for your two-step password.")
        }
        guard (resp as? HTTPURLResponse)?.statusCode == 200, delegate.seenFingerprint == fp,
              let token = obj["token"] as? String else {
            throw PairError.message(obj["error"] as? String ?? "Pairing failed.")
        }
        let p = Pairing(host: host, port: port, token: token, fingerprint: fp,
                        macName: obj["macName"] as? String ?? "Mac", deviceId: obj["deviceId"] as? String ?? "")
        // Re-pairing the same Mac replaces its old entry.
        pairings.removeAll { $0.id == p.id }
        pairings.append(p)
        switchTo(p.id)
        offerPasswordSetup = true
    }

    func switchTo(_ id: String) {
        guard pairings.contains(where: { $0.id == id }) else { return }
        disconnect()
        activeId = id
        persist()
        state = nil
        items = []
        screen = ""
        subscribed = nil
        seenPending = []
        notifications = []
        passwordPrompt = nil
        itemCache = [:]
        connect()
    }

    // Forgets one Mac on this phone (default: the active one) and moves to the next.
    func unpair(_ id: String? = nil) {
        let target = id ?? pairing?.id
        let wasActive = target == pairing?.id
        pairings.removeAll { $0.id == target }
        if wasActive {
            disconnect()
            state = nil
            passwordPrompt = nil
            activeId = pairings.first?.id
            persist()
            if pairing != nil { connect() }
        } else {
            persist()
        }
    }

    func updateHost(_ host: String, port: Int) {
        guard let i = pairings.firstIndex(where: { $0.id == pairing?.id }) else { return }
        pairings[i].host = host
        pairings[i].port = port
        persist()
        disconnect()
        connect()
    }

    enum PairError: LocalizedError {
        case message(String)
        case needPassword(String)
        var errorDescription: String? {
            switch self { case .message(let m), .needPassword(let m): m }
        }
    }

    // MARK: Connection

    func connect() {
        guard let p = pairing else { return }
        wantConnection = true
        guard socket == nil else { return }
        connection = .connecting
        needsFlush = true
        let hosts = candidates(p)
        let host = hosts[candidateIndex % hosts.count]
        connectingHost = host
        let s = URLSession(configuration: .default, delegate: PinningDelegate(expected: p.fingerprint), delegateQueue: nil)
        var req = URLRequest(url: URL(string: "wss://\(Self.urlHost(host)):\(p.port)/ws")!)
        req.setValue("Bearer \(p.token)", forHTTPHeaderField: "Authorization")
        req.timeoutInterval = 5
        let task = s.webSocketTask(with: req)
        session = s
        socket = task
        task.resume()
        receive(task)
        send(["t": "fg", "value": true])
        loadNotifications()
        if let subscribed { send(["t": "subscribe", "sessionId": subscribed]) }
    }

    // MARK: Staying connected

    private var suspended = false
    private var heartbeat: Task<Void, Never>?

    /// App went to the background: iOS will freeze it and the connection dies silently, so close it now.
    func enterBackground() {
        setForeground(false)
        suspended = true
        heartbeat?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        connection = .disconnected
    }

    /// App is on screen again: always start a fresh connection (an old one may be dead without saying so).
    func enterForeground() {
        suspended = false
        if socket != nil {
            heartbeat?.cancel()
            socket?.cancel(with: .goingAway, reason: nil)
            socket = nil
            session?.invalidateAndCancel()
            session = nil
        }
        candidateIndex = 0
        retry = 0
        connect()
    }

    private final class Once: @unchecked Sendable {
        private var done = false
        private let lock = NSLock()
        func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }

    private static func ping(_ task: URLSessionWebSocketTask, timeout: Double) async -> Bool {
        await withCheckedContinuation { c in
            let once = Once()
            task.sendPing { error in if once.claim() { c.resume(returning: error == nil) } }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { if once.claim() { c.resume(returning: false) } }
        }
    }

    /// Every 12 s: is the Mac still answering? If not, reconnect instead of sending into a dead connection.
    private func startHeartbeat(_ task: URLSessionWebSocketTask) {
        heartbeat?.cancel()
        heartbeat = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(12))
                guard let self, self.socket === task, !Task.isCancelled else { return }
                self.expireStuckMessages()
                if await Self.ping(task, timeout: 6) { continue }
                guard self.socket === task else { return }
                task.cancel(with: .goingAway, reason: nil)
                self.socketDied(URLError(.networkConnectionLost), closeCode: 0)
                return
            }
        }
    }

    /// Hands every message still waiting to the (new) connection. The Mac ignores ones it already handled.
    private func flushOutgoing() {
        var changed = false
        for i in outgoing.indices where outgoing[i].status == .sending {
            let o = outgoing[i]
            var m: [String: Any] = ["t": "send", "sessionId": o.sessionId, "text": o.text, "mode": "auto", "clientId": o.id]
            if !o.images.isEmpty { m["images"] = o.images.map { $0.base64EncodedString() } }
            send(m)
            outgoing[i].lastTry = Date()
            changed = true
        }
        if changed { saveOutgoing() }
    }

    /// A message the Mac never answered about (90 s after it was handed over) stops spinning.
    private func expireStuckMessages() {
        var changed = false
        for i in outgoing.indices where outgoing[i].status == .sending {
            if let t = outgoing[i].lastTry, Date().timeIntervalSince(t) > 90 {
                outgoing[i].status = .failed
                outgoing[i].note = "No answer from the Mac. It may still have arrived: check the chat, or retry."
                changed = true
            }
        }
        if changed { saveOutgoing() }
    }

    func disconnect() {
        wantConnection = false
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        connection = .disconnected
    }

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, self.socket === task else { return }
                switch result {
                case .success(let message):
                    if self.connection != .connected {
                        self.connection = .connected
                        self.retry = 0
                        self.candidateIndex = 0
                        self.startHeartbeat(task)
                        // Remember which address worked, so it's tried first next time.
                        if let h = self.connectingHost { self.updateActive { $0.host = h } }
                    }
                    if case .string(let text) = message { self.handle(Data(text.utf8)) }
                    if case .data(let data) = message { self.handle(data) }
                    self.receive(task)
                case .failure(let error):
                    self.socketDied(error, closeCode: task.closeCode.rawValue)
                }
            }
        }
    }

    private func socketDied(_ error: Error, closeCode: Int) {
        heartbeat?.cancel()
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        if closeCode == 4001 {
            connection = .failed("This iPhone was unpaired on the Mac.")
            return
        }
        connection = .failed(Self.describe(error))
        guard wantConnection, !suspended else { return }
        // Try the Mac's other local addresses before backing off.
        if let p = pairing, candidateIndex + 1 < candidates(p).count {
            candidateIndex += 1
            connection = .connecting
            connect()
            return
        }
        candidateIndex = 0
        retry += 1
        let delay = min(Double(1 << min(retry, 4)), 15)
        Task { @MainActor in
            // Every address failed: the Mac's internet address may have changed while the app was closed.
            if await self.lookUpAddress(), self.wantConnection, !self.suspended, self.socket == nil {
                self.connect()
                return
            }
            try? await Task.sleep(for: .seconds(delay))
            if self.wantConnection && !self.suspended && self.socket == nil { self.connect() }
        }
    }

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        switch ns.code {
        case NSURLErrorCannotConnectToHost, NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost:
            return "Can't reach the Mac. Is it on and is the bridge running (ccr status)? On mobile data, its router also has to let CC Remote in (see Settings → Mobile data)."
        case NSURLErrorCancelled:
            // Our pinning check cancels the connection when the certificate isn't this Mac's.
            return "Something other than your Mac answered, or the Mac's security key changed. If it keeps happening, re-pair from Settings."
        case NSURLErrorServerCertificateUntrusted, NSURLErrorSecureConnectionFailed:
            return "Couldn't make a secure connection to the Mac. Check that it's on and on the same Wi-Fi."
        case NSURLErrorBadServerResponse:
            return "The Mac refused this iPhone. Re-pair from Settings."
        default:
            return ns.localizedDescription
        }
    }

    private func handle(_ data: Data) {
        guard let head = try? JSONDecoder().decode(Head.self, from: data) else { return }
        let dec = JSONDecoder()
        switch head.t {
        case "state":
            guard let s = try? dec.decode(BridgeState.self, from: data) else { return }
            let newOnes = s.pending.filter { !seenPending.contains($0.id) }
            seenPending = Set(s.pending.map(\.id))
            state = s
            passwordPrompt = nil
            if needsFlush { needsFlush = false; flushOutgoing() }
            if let addrs = s.addresses?.map(\.address), !addrs.isEmpty {
                updateActive { $0.hosts = addrs }
            }
            if let topic = s.ntfyTopic {
                updateActive { $0.ntfyTopic = topic; $0.ntfyServer = s.ntfyServer }
            }
            if !newOnes.isEmpty { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
        case "passwordRequired":
            struct M: Decodable { let reason: String; let error: String?; let lockedFor: Double? }
            guard let m = try? dec.decode(M.self, from: data) else { return }
            passwordBusy = false
            let locked = (m.lockedFor ?? 0) > 0 ? Date().addingTimeInterval(m.lockedFor! / 1000) : nil
            passwordPrompt = PasswordPrompt(reason: m.reason, error: m.error, lockedUntil: locked)
            if m.error != nil { UINotificationFeedbackGenerator().notificationOccurred(.error) }
        case "passwordOk":
            passwordBusy = false
            passwordPrompt = nil
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            // Whatever the app sent before the password was dropped by the Mac: send it again.
            send(["t": "fg", "value": true])
            loadNotifications()
            if let subscribed { send(["t": "subscribe", "sessionId": subscribed]) }
        case "passwordResult":
            struct M: Decodable { let ok: Bool; let error: String? }
            guard let m = try? dec.decode(M.self, from: data) else { return }
            passwordReply?(m.ok, m.error)
            passwordReply = nil
        case "items":
            guard let m = try? dec.decode(ItemsMsg.self, from: data), m.sessionId == subscribed else { return }
            if m.reset { items = m.items; itemsLoaded = true } else {
                let known = Set(items.map(\.id))
                items.append(contentsOf: m.items.filter { !known.contains($0.id) })
            }
            reconcileOutgoing(with: m.items, sessionId: m.sessionId)
            if items.count > 500 { items.removeFirst(items.count - 500) }
            itemCache[m.sessionId] = items
        case "screen":
            guard let m = try? dec.decode(ScreenMsg.self, from: data), m.sessionId == subscribed else { return }
            screen = m.text
        case "toast":
            guard let m = try? dec.decode(ToastMsg.self, from: data) else { return }
            toast = Toast(text: m.text, isError: m.level == "error")
        case "event":
            guard let m = try? dec.decode(EventMsg.self, from: data) else { return }
            if let item = m.item { addNotification(item) }
            // Don't banner the session you're already looking at, except for things that need you.
            let needsYou = m.kind == "permission" || m.kind == "question" || m.kind == "stop"
            if m.sessionId != subscribed || needsYou {
                Notifier.shared.banner(m.title, subtitle: m.subtitle, body: m.body, sessionId: m.sessionId,
                                       approvalId: m.kind == "permission" && m.answerable ? m.requestId : nil)
            }
        case "opened":
            guard let m = try? dec.decode(OpenedMsg.self, from: data) else { return }
            openSessionId = m.sessionId
        case "sendResult":
            guard let m = try? dec.decode(SendResultMsg.self, from: data),
                  let i = outgoing.firstIndex(where: { $0.id == m.clientId }) else { return }
            outgoing[i].status = Outgoing.Status(rawValue: m.status) ?? .sent
            outgoing[i].note = m.note
            saveOutgoing()
            if outgoing[i].status == .failed { UINotificationFeedbackGenerator().notificationOccurred(.error) }
        case "notifications":
            guard let m = try? dec.decode(NotificationsMsg.self, from: data) else { return }
            notifications = m.items
        case "notification":
            guard let m = try? dec.decode(NotificationMsg.self, from: data) else { return }
            addNotification(m.item)
        case "recentDirs":
            guard let m = try? dec.decode(DirsMsg.self, from: data) else { return }
            recentDirs = m.dirs
        default: break
        }
    }

    private struct Head: Decodable { let t: String }
    private struct ItemsMsg: Decodable { let sessionId: String; let items: [TranscriptItem]; let reset: Bool }
    private struct ScreenMsg: Decodable { let sessionId: String; let text: String }
    private struct ToastMsg: Decodable { let text: String; let level: String? }
    private struct DirsMsg: Decodable { let dirs: [String] }
    private struct EventMsg: Decodable {
        let kind: String; let sessionId: String; let requestId: String?
        let title: String; let subtitle: String; let body: String; let answerable: Bool
        let item: NotificationItem?
    }
    private struct NotificationsMsg: Decodable { let items: [NotificationItem] }
    private struct SendResultMsg: Decodable { let clientId: String; let status: String; let note: String? }
    private struct NotificationMsg: Decodable { let item: NotificationItem }

    private func addNotification(_ item: NotificationItem) {
        guard !notifications.contains(where: { $0.id == item.id }) else { return }
        notifications.insert(item, at: 0)
        if notifications.count > 200 { notifications.removeLast(notifications.count - 200) }
    }

    private var seenKey: String { "notificationsSeenAt-\(pairing?.id ?? "")" }

    func loadNotifications() {
        notificationsSeenAt = UserDefaults.standard.double(forKey: seenKey)
        send(["t": "notifications"])
    }

    func markNotificationsSeen() {
        notificationsSeenAt = notifications.first?.at ?? notificationsSeenAt
        UserDefaults.standard.set(notificationsSeenAt, forKey: seenKey)
    }
    private struct OpenedMsg: Decodable { let sessionId: String }

    private func send(_ obj: [String: Any]) {
        guard let socket, let data = try? JSONSerialization.data(withJSONObject: obj),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(.string(text)) { _ in }
    }

    // MARK: Commands

    func setForeground(_ fg: Bool) { send(["t": "fg", "value": fg]) }

    func subscribe(_ sessionId: String) {
        // Show the copy from last time straight away; the Mac's fresh history replaces it.
        if subscribed != sessionId { items = itemCache[sessionId] ?? []; screen = "" }
        itemsLoaded = false
        subscribed = sessionId
        send(["t": "subscribe", "sessionId": sessionId])
    }

    func unsubscribe(_ sessionId: String) {
        guard subscribed == sessionId else { return }
        subscribed = nil
        send(["t": "unsubscribe"])
    }

    enum SendMode: String { case auto, vscode, fork, queue }

    func sendText(_ text: String, to sessionId: String, mode: SendMode = .auto, images: [Data] = []) {
        let id = UUID().uuidString
        // The Mac sends this text when only images are attached; matching it later replaces the local bubble.
        let shown = text.isEmpty && !images.isEmpty ? "Please look at the attached image." : text
        outgoing.append(Outgoing(id: id, sessionId: sessionId, text: shown, status: .sending,
                                 note: nil, images: images, lastTry: connection == .connected ? Date() : nil))
        saveOutgoing()
        // Not connected right now: it's sent as soon as the connection is back (flushOutgoing).
        guard connection == .connected else { if !suspended && socket == nil { connect() }; return }
        var m: [String: Any] = ["t": "send", "sessionId": sessionId, "text": text, "mode": mode.rawValue, "clientId": id]
        if !images.isEmpty { m["images"] = images.map { $0.base64EncodedString() } }
        send(m)
    }

    func sendKeys(_ keys: [String], to sessionId: String) {
        send(["t": "keys", "sessionId": sessionId, "keys": keys])
    }

    func clearQueue(_ sessionId: String) { send(["t": "unqueue", "sessionId": sessionId]) }

    func allow(_ req: PendingRequest, suggestion: Int? = nil) {
        var m: [String: Any] = ["t": "decide", "requestId": req.id, "behavior": "allow"]
        if let suggestion { m["suggestion"] = suggestion }
        send(m)
    }

    func deny(_ req: PendingRequest, message: String?, interrupt: Bool = false) {
        var m: [String: Any] = ["t": "decide", "requestId": req.id, "behavior": "deny", "interrupt": interrupt]
        if let message, !message.isEmpty { m["message"] = message }
        send(m)
    }

    // From the Allow / Deny buttons on a notification.
    func decide(requestId: String, allow: Bool) {
        if allow { send(["t": "decide", "requestId": requestId, "behavior": "allow"]) }
        else { send(["t": "decide", "requestId": requestId, "behavior": "deny"]) }
    }

    func answer(_ req: PendingRequest, answers: [String: String]) {
        send(["t": "decide", "requestId": req.id, "answers": answers])
    }

    func answerOnMac(_ req: PendingRequest) {
        send(["t": "decide", "requestId": req.id, "behavior": "release"])
    }

    func loadRecentDirs() { send(["t": "recentDirs"]) }
    func newSession(cwd: String, text: String) { send(["t": "newSession", "cwd": cwd, "text": text, "target": "vscode"]) }

    static func urlHost(_ host: String) -> String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }
}
