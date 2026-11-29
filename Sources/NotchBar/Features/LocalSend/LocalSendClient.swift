import Foundation
import CryptoKit
import Darwin

/// The sending side (protocol section 4) and the HTTP fallback scan (section 3.2).
///
/// A LocalSend device normally presents a self-signed certificate. The spec doesn't tie the
/// certificate to anything but the fingerprint, so by default the certificate is accepted
/// as is. Set `pinFingerprint` to also require that the certificate's SHA-256 equals the
/// fingerprint the device announced (stricter, but untested against every implementation).
final class LocalSendClient: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    static let pinFingerprint = false

    enum SendError: LocalizedError {
        case declined, busy, pinRequired, tooMany, checksum, unreachable(String), http(Int)
        var errorDescription: String? {
            switch self {
            case .declined: return "Declined"
            case .busy: return "Device is busy"
            case .pinRequired: return "Device needs a PIN (not supported)"
            case .tooMany: return "Too many requests"
            case .checksum: return "Checksum mismatch"
            case .unreachable(let reason): return "Couldn't reach the device (\(reason))"
            case .http(let code): return "Device answered \(code)"
            }
        }
    }

    private var session: URLSession!
    private var expectedFingerprint: String?
    private let identity: SecIdentity?
    private var progress: ((Int64) -> Void)?
    private var sessionToCancel: (device: LSDevice, id: String)?

    init(expectedFingerprint: String? = nil, identity: SecIdentity? = nil) {
        self.expectedFingerprint = expectedFingerprint
        self.identity = identity
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120      // prepare-upload waits for the person to accept
        config.timeoutIntervalForResource = 6 * 3600
        config.waitsForConnectivity = false
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    // MARK: TLS

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodClientCertificate, let identity {
            completionHandler(.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .none)); return
        }
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil); return
        }
        if Self.pinFingerprint, let expected = expectedFingerprint, expected.count == 64,
           let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first {
            let hash = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
            guard hash.caseInsensitiveCompare(expected) == .orderedSame else {
                completionHandler(.cancelAuthenticationChallenge, nil); return
            }
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        progress?(totalBytesSent)
    }

    // MARK: Requests

    private func url(_ device: LSDevice, _ path: String, _ query: [String: String] = [:]) -> URL {
        var c = URLComponents()
        c.scheme = device.scheme
        c.host = device.address
        c.port = device.port
        c.path = "/api/localsend/v2/" + path
        if !query.isEmpty { c.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        return c.url!
    }

    /// Sends staged files or text to `device`. `report` gets the fraction sent, 0...1.
    /// - Parameter accepted: called when the device has accepted and bytes start to flow.
    func send(_ items: [LSOutgoing], to device: LSDevice, from me: LSDeviceInfo,
              accepted: @escaping () -> Void, report: @escaping (Double) -> Void) async throws {
        var files: [String: LSFileMeta] = [:]
        for item in items {
            var meta = LSFileMeta(id: item.id, fileName: item.name, size: item.size, fileType: item.mime, sha256: nil, preview: nil)
            if case .text(let text) = item.source { meta.preview = text }
            files[item.id] = meta
        }
        var request = URLRequest(url: url(device, "prepare-upload"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(LSPrepareUploadRequest(info: me, files: files))

        let reply: (Data, URLResponse)
        do { reply = try await session.data(for: request) }
        catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            let code = (error as NSError).code
            throw SendError.unreachable("\(code): \(error.localizedDescription)")
        }
        let (data, response) = reply
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 204: accepted(); report(1); return                 // text delivered, nothing to upload
        case 200: break
        case 401: throw SendError.pinRequired
        case 403: throw SendError.declined
        case 409: throw SendError.busy
        case 429: throw SendError.tooMany
        default: throw SendError.http(status)
        }
        let prepared = try JSONDecoder().decode(LSPrepareUploadResponse.self, from: data)
        sessionToCancel = (device, prepared.sessionId)
        accepted()

        let total = max(1, items.reduce(Int64(0)) { $0 + $1.size })
        var done: Int64 = 0
        for item in items {
            try Task.checkCancellation()
            guard case .file(let fileURL) = item.source, let token = prepared.files[item.id] else { continue }
            var up = URLRequest(url: url(device, "upload", ["sessionId": prepared.sessionId, "fileId": item.id, "token": token]))
            up.httpMethod = "POST"
            up.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            up.timeoutInterval = 60
            let base = done
            progress = { sent in report(Double(base + sent) / Double(total)) }
            let (_, upResponse) = try await session.upload(for: up, fromFile: fileURL)
            let code = (upResponse as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw code == 422 ? SendError.checksum : (code == 403 ? SendError.declined : SendError.http(code)) }
            done += item.size
            report(Double(done) / Double(total))
        }
        sessionToCancel = nil
    }

    /// Tells the receiver the sender gave up (protocol section 4.3).
    func cancel() async {
        session.getAllTasks { $0.forEach { $0.cancel() } }
        guard let (device, id) = sessionToCancel else { return }
        var request = URLRequest(url: url(device, "cancel", ["sessionId": id]))
        request.httpMethod = "POST"
        request.timeoutInterval = 3
        let quick = LocalSendClient(expectedFingerprint: device.info.fingerprint, identity: identity)
        _ = try? await quick.session.data(for: request)
    }

    /// Answers a peer's announcement with our own info (protocol section 3.1, "Response").
    func register(with device: LSDevice, me: LSDeviceInfo) async -> Bool {
        var body = me; body.announce = nil
        var request = URLRequest(url: url(device, "register"))
        request.httpMethod = "POST"
        request.timeoutInterval = 4
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONEncoder().encode(body)
        guard let (_, response) = try? await session.data(for: request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    // MARK: HTTP fallback scan (section 3.2)

    /// Registers with every host on this Mac's local /24 networks, for networks where multicast is blocked.
    static func scanLocalNetworks(me: LSDeviceInfo, identity: SecIdentity?, found: @escaping (LSDeviceInfo, String) -> Void) async {
        let own = Set(localIPv4Addresses())
        var targets: [String] = []
        for ip in own {
            let parts = ip.split(separator: ".")
            guard parts.count == 4 else { continue }
            for host in 1...254 { let a = "\(parts[0]).\(parts[1]).\(parts[2]).\(host)"; if !own.contains(a) { targets.append(a) } }
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.2
        let client = LocalSendClient(identity: identity)
        let session = URLSession(configuration: config, delegate: client, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var body = me; body.announce = nil
        guard let payload = try? JSONEncoder().encode(body) else { return }

        @Sendable func register(_ ip: String) async -> Void {
            for scheme in ["https", "http"] {
                guard let url = URL(string: "\(scheme)://\(ip):\(LocalSendIdentity.defaultPort)/api/localsend/v2/register") else { continue }
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = payload
                guard let (data, response) = try? await session.data(for: request),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      var info = try? JSONDecoder().decode(LSDeviceInfo.self, from: data) else { continue }
                info.port = LocalSendIdentity.defaultPort
                info.protocol = scheme
                let result = info
                DispatchQueue.main.async { found(result, ip) }
                return
            }
        }

        await withTaskGroup(of: Void.self) { group in
            var iterator = targets.makeIterator()
            func next() -> String? { iterator.next() }
            var running = 0
            while running < 48, let ip = next() { running += 1; group.addTask { await register(ip) } }
            while await group.next() != nil {
                if let ip = next() { group.addTask { await register(ip) } }
            }
        }
    }

    static func localIPv4Addresses() -> [String] {
        var result: [String] = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let addr = ptr.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append(String(cString: host))
            }
        }
        return result
    }
}
