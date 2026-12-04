import Foundation
import Network
import Security

// Connections to the bridge go through Network.framework rather than URLSession.
//
// The bridge has a self-signed certificate, and the app pins it: only the exact certificate recorded at
// pairing is accepted (`expected`), checked in the TLS verify block below. URLSession additionally applies
// iOS's App Transport Security, which rejects self-signed certificates on internet addresses (it only
// relaxes for local-network ones), so the Mac was unreachable over mobile data. Network.framework uses the
// verify block as the whole trust decision, which keeps the pin as the check and leaves ATS on for the app.

/// Builds TLS options whose only trust rule is the pin. With `expected == nil` (first contact during
/// pairing) any certificate is accepted and its fingerprint is reported through `seen`.
private func pinnedTLS(expected: String?, queue: DispatchQueue, seen: @escaping (String?) -> Void) -> NWProtocolTLS.Options {
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
        let ref = sec_trust_copy_ref(trust).takeRetainedValue()
        guard let chain = SecTrustCopyCertificateChain(ref) as? [SecCertificate], let leaf = chain.first else {
            seen(nil); complete(false); return
        }
        let fp = PinningDelegate.fingerprint(leaf)
        seen(fp)
        complete(expected == nil || expected == fp)
    }, queue)
    return tls
}

private func endpointURL(scheme: String, host: String, port: Int, path: String) -> URL? {
    URL(string: "\(scheme)://\(BridgeClient.urlHost(host)):\(port)\(path)")
}

/// The live WebSocket to the bridge. Callbacks arrive on a private queue.
final class PinnedSocket: @unchecked Sendable {
    /// Every message from the bridge.
    var onMessage: ((Data) -> Void)?
    /// Called once when the connection ends, with an error the app can describe and the WebSocket close code.
    var onClose: ((Error, Int) -> Void)?

    private let conn: NWConnection
    private let queue = DispatchQueue(label: "ccremote.socket")
    private let timeout: Double
    private var ready = false
    private var closed = false
    private var waitingSends: [Data] = []
    private var tlsResult: Bool?     // nil: TLS not reached; false: certificate isn't this Mac's

    init?(host: String, port: Int, token: String, fingerprint: String, timeout: Double = 8) {
        guard let url = endpointURL(scheme: "wss", host: host, port: port, path: "/ws") else { return nil }
        self.timeout = timeout
        let q = queue
        var verdict: Bool?
        let tls = pinnedTLS(expected: fingerprint, queue: q) { fp in verdict = (fp == fingerprint) }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = Int(timeout)
        tcp.noDelay = true
        let params = NWParameters(tls: tls, tcp: tcp)
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 32 << 20
        ws.setAdditionalHeaders([("Authorization", "Bearer \(token)")])
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        conn = NWConnection(to: .url(url), using: params)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.tlsResult = verdict
            self.stateChanged(state)
        }
    }

    func start() {
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, !self.ready, !self.closed else { return }
            self.finish(URLError(.timedOut), code: 0)
        }
    }

    func send(_ text: String) {
        let data = Data(text.utf8)
        queue.async {
            guard !self.closed else { return }
            if self.ready { self.write(data) } else { self.waitingSends.append(data) }
        }
    }

    /// WebSocket ping; `done(true)` when the pong comes back.
    func ping(_ done: @escaping (Bool) -> Void) {
        queue.async {
            guard self.ready, !self.closed else { done(false); return }
            let meta = NWProtocolWebSocket.Metadata(opcode: .ping)
            meta.setPongHandler(self.queue) { error in done(error == nil) }
            let ctx = NWConnection.ContentContext(identifier: "ping", metadata: [meta])
            self.conn.send(content: Data(), contentContext: ctx, isComplete: true, completion: .idempotent)
        }
    }

    func cancel() {
        queue.async {
            self.closed = true
            self.onMessage = nil
            self.onClose = nil
            self.conn.cancel()
        }
    }

    private func write(_ data: Data) {
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "text", metadata: [meta])
        conn.send(content: data, contentContext: ctx, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func stateChanged(_ state: NWConnection.State) {
        switch state {
        case .ready:
            ready = true
            for d in waitingSends { write(d) }
            waitingSends = []
            receiveNext()
        case .waiting(let error), .failed(let error):
            finish(mapped(error), code: 0)
        case .cancelled:
            finish(URLError(.networkConnectionLost), code: 0)
        default:
            break
        }
    }

    /// Errors as URLErrors, so the app's existing messages ("Can't reach the Mac", …) still apply.
    private func mapped(_ error: NWError) -> Error {
        if tlsResult == false { return URLError(.cancelled) }               // not this Mac's certificate
        if tlsResult == true && !ready { return URLError(.badServerResponse) } // TLS fine, the bridge said no
        switch error {
        case .posix(let code) where code == .ETIMEDOUT: return URLError(.timedOut)
        case .posix(let code) where code == .ECONNREFUSED || code == .EHOSTUNREACH || code == .ENETUNREACH || code == .EHOSTDOWN:
            return URLError(.cannotConnectToHost)
        case .tls: return URLError(.secureConnectionFailed)
        default: return URLError(.cannotConnectToHost)
        }
    }

    private func receiveNext() {
        conn.receiveMessage { [weak self] content, context, _, error in
            guard let self, !self.closed else { return }
            if let error { self.finish(self.mapped(error), code: 0); return }
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if meta?.opcode == .close {
                let code: Int
                switch meta?.closeCode {
                case .privateCode(let c)?: code = Int(c)
                case .applicationCode(let c)?: code = Int(c)
                case .protocolCode(let c)?: code = Int(c.rawValue)
                default: code = 0
                }
                self.finish(URLError(.networkConnectionLost), code: code)
                return
            }
            if let content, meta?.opcode == .text || meta?.opcode == .binary { self.onMessage?(content) }
            self.receiveNext()
        }
    }

    private func finish(_ error: Error, code: Int) {
        guard !closed else { return }
        closed = true
        let cb = onClose
        onMessage = nil
        onClose = nil
        conn.cancel()
        cb?(error, code)
    }
}

/// One HTTPS request to the bridge (pairing), with the same pinning. Returns the status, body and the
/// fingerprint of the certificate the Mac presented.
enum PinnedHTTP {
    struct Response { let status: Int; let body: Data; let fingerprint: String? }

    static func request(host: String, port: Int, method: String, path: String, json: Data? = nil,
                        expected: String? = nil, timeout: Double = 8) async throws -> Response {
        let queue = DispatchQueue(label: "ccremote.http")
        final class Box: @unchecked Sendable { var fp: String?; var buffer = Data(); var done = false }
        let box = Box()
        let tls = pinnedTLS(expected: expected, queue: queue) { box.fp = $0 }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = Int(timeout)
        let conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: UInt16(port)),
                                using: NWParameters(tls: tls, tcp: tcp))
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Response, Error>) in
            func end(_ result: Result<Response, Error>) {
                guard !box.done else { return }
                box.done = true
                conn.cancel()
                c.resume(with: result)
            }
            func read() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, isComplete, error in
                    if let data { box.buffer.append(data) }
                    if isComplete || error != nil {
                        if let r = parse(box.buffer, fingerprint: box.fp) { end(.success(r)) }
                        else { end(.failure(error ?? URLError(.badServerResponse))) }
                        return
                    }
                    read()
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    var head = "\(method) \(path) HTTP/1.1\r\nHost: \(BridgeClient.urlHost(host)):\(port)\r\nConnection: close\r\nAccept: application/json\r\n"
                    if let json { head += "Content-Type: application/json\r\nContent-Length: \(json.count)\r\n" }
                    var payload = Data((head + "\r\n").utf8)
                    if let json { payload.append(json) }
                    conn.send(content: payload, completion: .contentProcessed { error in if let error { end(.failure(error)) } })
                    read()
                case .waiting(let error), .failed(let error):
                    end(.failure(box.fp != nil && expected != nil && box.fp != expected ? URLError(.cancelled) : error))
                default: break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { end(.failure(URLError(.timedOut))) }
        }
    }

    private static func parse(_ raw: Data, fingerprint: String?) -> Response? {
        guard let sep = raw.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: raw[..<sep.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2, let status = Int(parts[1]) else { return nil }
        var body = Data(raw[sep.upperBound...])
        if lines.contains(where: { $0.lowercased().hasPrefix("transfer-encoding:") && $0.lowercased().contains("chunked") }) {
            body = dechunk(body)
        }
        return Response(status: status, body: body, fingerprint: fingerprint)
    }

    private static func dechunk(_ data: Data) -> Data {
        var out = Data()
        var rest = data[...]
        while let lineEnd = rest.range(of: Data("\r\n".utf8)),
              let size = Int(String(decoding: rest[..<lineEnd.lowerBound], as: UTF8.self).split(separator: ";").first ?? "", radix: 16),
              size > 0 {
            let start = lineEnd.upperBound
            guard rest.distance(from: start, to: rest.endIndex) >= size else { break }
            let end = rest.index(start, offsetBy: size)
            out.append(contentsOf: rest[start..<end])
            rest = rest[end...].dropFirst(2)
        }
        return out
    }
}
