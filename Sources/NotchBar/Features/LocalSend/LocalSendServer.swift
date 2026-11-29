import Foundation
import Network
import Security
import CryptoKit

/// The receiving side: a small HTTP(S) server on port 53317 speaking the LocalSend v2 upload API.
///
/// It implements `/register`, `/info`, `/prepare-upload`, `/upload` and `/cancel`. Requests are
/// parsed by hand (there is no HTTP server in Network.framework). Every response closes the
/// connection, and uploads need a `Content-Length`, which is what LocalSend apps send.
final class LocalSendServer {
    // Callbacks all arrive on the main queue.
    var onRequest: ((LSIncomingRequest) -> Void)?
    var onProgress: ((String, Double) -> Void)?             // sender alias, 0...1
    var onFinished: ((LSDeviceInfo, [URL], String?) -> Void)?   // sender, saved files, received text
    var onCancelled: (() -> Void)?
    var onState: ((String?) -> Void)?                        // an error message, or nil when listening
    var onRegister: ((LSDeviceInfo, String) -> Void)?        // a peer that registered with us

    private let identity: LocalSendIdentity
    private let queue = DispatchQueue(label: "notchbar.localsend.server")
    private var listener: NWListener?
    private var session: Session?
    private var idleWork: DispatchWorkItem?

    private final class Session {
        let id = UUID().uuidString
        let sender: LSDeviceInfo
        let senderIP: String
        var tokens: [String: String] = [:]              // fileId -> token
        var files: [String: LSFileMeta]
        var saved: [URL] = []
        var receivedBytes: Int64 = 0
        let totalBytes: Int64
        var partials: [URL] = []
        init(sender: LSDeviceInfo, ip: String, files: [String: LSFileMeta]) {
            self.sender = sender; self.senderIP = ip; self.files = files
            totalBytes = max(1, files.values.reduce(0) { $0 + $1.size })
        }
    }

    init(identity: LocalSendIdentity) { self.identity = identity }

    // MARK: Lifecycle

    func start() {
        guard listener == nil else { return }
        do {
            let parameters: NWParameters
            if let secIdentity = identity.secIdentity, let nwIdentity = sec_identity_create(secIdentity) {
                let tls = NWProtocolTLS.Options()
                sec_protocol_options_set_local_identity(tls.securityProtocolOptions, nwIdentity)
                sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
                parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
            } else {
                parameters = NWParameters.tcp
            }
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: UInt16(LocalSendIdentity.defaultPort))!)
            listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
            listener.stateUpdateHandler = { [weak self] state in
                DispatchQueue.main.async {
                    switch state {
                    case .ready: self?.onState?(nil)
                    case .failed(let error):
                        self?.onState?("Couldn't listen on port \(LocalSendIdentity.defaultPort): \(error.localizedDescription). Is the LocalSend app already running?")
                    default: break
                    }
                }
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            DispatchQueue.main.async { self.onState?("Couldn't start receiving: \(error.localizedDescription)") }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.async { [weak self] in self?.endSession(deletePartials: true) }
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        var ip = ""
        if case let .hostPort(host, _) = connection.endpoint { ip = "\(host)".components(separatedBy: "%").first ?? "" }
        Handler(connection: connection, ip: ip, server: self).begin()
    }

    /// Parses one request, answers it, and closes.
    private final class Handler {
        let connection: NWConnection
        let ip: String
        unowned let server: LocalSendServer
        private var buffer = Data()
        private var method = "", path = "", query: [String: String] = [:]
        private var headers: [String: String] = [:]
        private var contentLength = 0
        private var bodyRead = 0
        private var body = Data()
        private var headersDone = false
        // upload state
        private var file: FileHandle?
        private var hasher: SHA256?
        private var uploadFileId: String?
        private var partURL: URL?

        init(connection: NWConnection, ip: String, server: LocalSendServer) {
            self.connection = connection; self.ip = ip; self.server = server
        }

        func begin() { receive() }

        private func receive() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [self] data, _, isComplete, error in
                if let data, !data.isEmpty { consume(data) }
                else if error != nil || isComplete { abandon() }
                else { receive() }
            }
        }

        private func consume(_ data: Data) {
            if !headersDone {
                buffer.append(data)
                guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                    if buffer.count > 64 * 1024 { respond(431) } else { receive() }
                    return
                }
                guard parseHead(buffer.subdata(in: 0..<range.lowerBound)) else { respond(400); return }
                headersDone = true
                let rest = buffer.subdata(in: range.upperBound..<buffer.count)
                buffer = Data()
                if headers["transfer-encoding"]?.lowercased().contains("chunked") == true { respond(411); return }
                contentLength = Int(headers["content-length"] ?? "0") ?? 0
                if path == "/api/localsend/v2/upload" {
                    guard prepareUpload() else { return }
                } else if contentLength > 8 * 1024 * 1024 {
                    respond(413); return
                }
                if !rest.isEmpty { feed(rest) } else if contentLength == 0 { finishBody() } else { receive() }
                return
            }
            feed(data)
        }

        private func feed(_ chunk: Data) {
            let remaining = contentLength - bodyRead
            let part = chunk.count > remaining ? chunk.prefix(remaining) : chunk
            bodyRead += part.count
            if path == "/api/localsend/v2/upload" {
                file?.write(Data(part)); hasher?.update(data: part)
                server.uploadedBytes(Int64(part.count))
            } else {
                body.append(part)
            }
            if bodyRead >= contentLength { finishBody() } else { receive() }
        }

        private func parseHead(_ head: Data) -> Bool {
            guard let text = String(data: head, encoding: .utf8) else { return false }
            let lines = text.components(separatedBy: "\r\n")
            let first = lines[0].split(separator: " ")
            guard first.count >= 2 else { return false }
            method = String(first[0])
            let target = String(first[1])
            if let comps = URLComponents(string: "http://x" + target) {
                path = comps.path
                for item in comps.queryItems ?? [] { query[item.name] = item.value ?? "" }
            } else { return false }
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
            }
            return true
        }

        // MARK: Routing

        private func finishBody() {
            switch (method, path) {
            case ("GET", "/api/localsend/v2/info"):
                respondJSON(200, server.identity.info(announce: nil))
            case ("POST", "/api/localsend/v2/register"):
                if let info = try? JSONDecoder().decode(LSDeviceInfo.self, from: body) {
                    var peer = info
                    if peer.port == nil { peer.port = LocalSendIdentity.defaultPort }
                    let address = ip
                    DispatchQueue.main.async { [server] in server.onRegister?(peer, address) }
                }
                respondJSON(200, server.identity.info(announce: nil))
            case ("POST", "/api/localsend/v2/prepare-upload"):
                prepareUploadRequest()
            case ("POST", "/api/localsend/v2/upload"):
                finishUpload()
            case ("POST", "/api/localsend/v2/cancel"):
                server.cancel(sessionId: query["sessionId"], ip: ip)
                respond(200)
            default:
                respond(404)
            }
        }

        private func prepareUploadRequest() {
            guard let request = try? JSONDecoder().decode(LSPrepareUploadRequest.self, from: body), !request.files.isEmpty else {
                respond(400); return
            }
            server.prepare(request: request, ip: ip) { [self] result in
                switch result {
                case .accepted(let response): respondJSON(200, response)
                case .noTransferNeeded: respond(204)
                case .busy: respond(409)
                case .declined: respond(403)
                }
            }
        }

        // MARK: Upload

        private func prepareUpload() -> Bool {
            guard let sessionId = query["sessionId"], let fileId = query["fileId"], let token = query["token"],
                  let target = server.beginUpload(sessionId: sessionId, fileId: fileId, token: token, ip: ip) else {
                respond(403); return false
            }
            uploadFileId = fileId
            partURL = target
            FileManager.default.createFile(atPath: target.path, contents: nil)
            file = try? FileHandle(forWritingTo: target)
            if server.expectsHash(sessionId: sessionId, fileId: fileId) { hasher = SHA256() }
            guard file != nil else { respond(500); return false }
            return true
        }

        private func finishUpload() {
            try? file?.close(); file = nil
            guard let fileId = uploadFileId, let partURL else { respond(400); return }
            let digest = hasher.map { Data($0.finalize()).map { String(format: "%02x", $0) }.joined() }
            switch server.completeUpload(fileId: fileId, partURL: partURL, sha256: digest) {
            case .ok: respond(200)
            case .checksumMismatch: respond(422)
            case .failed: respond(500)
            }
        }

        // MARK: Responses

        private func respondJSON<T: Encodable>(_ status: Int, _ value: T) {
            respond(status, body: try? JSONEncoder().encode(value), type: "application/json")
        }

        func respond(_ status: Int, body: Data? = nil, type: String? = nil) {
            let reason = [200: "OK", 204: "No Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 409: "Conflict",
                          411: "Length Required", 413: "Payload Too Large", 422: "Unprocessable Entity",
                          431: "Request Header Fields Too Large", 500: "Internal Server Error"][status] ?? "Error"
            var head = "HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\nContent-Length: \(body?.count ?? 0)\r\n"
            if let type { head += "Content-Type: \(type)\r\n" }
            head += "\r\n"
            var out = Data(head.utf8)
            if let body { out.append(body) }
            if status != 200 && uploadFileId != nil { try? file?.close(); file = nil; server.discardPartial(partURL) }
            connection.send(content: out, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { [connection] _ in connection.cancel() })
        }

        /// The sender hung up mid-upload.
        private func abandon() {
            try? file?.close(); file = nil
            if uploadFileId != nil { server.discardPartial(partURL) }
            connection.cancel()
        }
    }

    // MARK: Session logic (always on `queue`)

    enum PrepareResult { case accepted(LSPrepareUploadResponse), noTransferNeeded, busy, declined }

    private func prepare(request: LSPrepareUploadRequest, ip: String, completion: @escaping (PrepareResult) -> Void) {
        if session != nil { completion(.busy); return }
        let pending = Session(sender: request.info, ip: ip, files: request.files)
        session = pending     // holds the slot while the person decides
        armIdleTimer(seconds: 90)

        let files = request.files.values.sorted { $0.fileName < $1.fileName }
        let isText = files.count == 1 && files[0].fileType.hasPrefix("text/") && files[0].preview != nil
        var decided = false
        let incoming = LSIncomingRequest(sender: request.info, files: files) { [weak self] accepted in
            self?.queue.async {
                guard let self, !decided, self.session === pending else { return }
                decided = true
                guard accepted else { self.endSession(deletePartials: true); completion(.declined); return }
                if isText {
                    let text = files[0].preview ?? ""
                    self.endSession(deletePartials: false)
                    DispatchQueue.main.async { self.onFinished?(request.info, [], text) }
                    completion(.noTransferNeeded)
                    return
                }
                for file in files { pending.tokens[file.id] = UUID().uuidString }
                self.armIdleTimer(seconds: 120)
                completion(.accepted(LSPrepareUploadResponse(sessionId: pending.id, files: pending.tokens)))
            }
        }
        DispatchQueue.main.async { self.onRequest?(incoming) }
    }

    private func armIdleTimer(seconds: Double) {
        idleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endSession(deletePartials: true) }
        idleWork = work
        queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    fileprivate func beginUpload(sessionId: String, fileId: String, token: String, ip: String) -> URL? {
        // Handlers run on `queue`, so this is already serialised.
        guard let s = session, s.id == sessionId, s.senderIP == ip, s.tokens[fileId] == token, let meta = s.files[fileId] else { return nil }
        armIdleTimer(seconds: 120)
        let url = Self.uniqueURL(for: meta.fileName, suffix: ".part")
        s.partials.append(url)
        return url
    }

    fileprivate func expectsHash(sessionId: String, fileId: String) -> Bool { session?.files[fileId]?.sha256 != nil }

    fileprivate func uploadedBytes(_ count: Int64) {
        guard let s = session else { return }
        s.receivedBytes += count
        armIdleTimer(seconds: 120)
        let fraction = min(1, Double(s.receivedBytes) / Double(s.totalBytes)), alias = s.sender.alias
        DispatchQueue.main.async { self.onProgress?(alias, fraction) }
    }

    enum Completion { case ok, checksumMismatch, failed }

    fileprivate func completeUpload(fileId: String, partURL: URL, sha256: String?) -> Completion {
        guard let s = session, let meta = s.files[fileId] else { return .failed }
        if let expected = meta.sha256, let actual = sha256, expected.caseInsensitiveCompare(actual) != .orderedSame {
            try? FileManager.default.removeItem(at: partURL)
            return .checksumMismatch
        }
        let final = Self.uniqueURL(for: meta.fileName, suffix: "")
        do { try FileManager.default.moveItem(at: partURL, to: final) } catch { return .failed }
        s.partials.removeAll { $0 == partURL }
        s.saved.append(final)
        s.tokens[fileId] = nil
        if s.tokens.isEmpty {
            let sender = s.sender, saved = s.saved
            endSession(deletePartials: false)
            DispatchQueue.main.async { self.onFinished?(sender, saved, nil) }
        }
        return .ok
    }

    fileprivate func discardPartial(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    fileprivate func cancel(sessionId: String?, ip: String) {
        guard let s = session, s.id == sessionId, s.senderIP == ip else { return }
        endSession(deletePartials: true)
        DispatchQueue.main.async { self.onCancelled?() }
    }

    private func endSession(deletePartials: Bool) {
        idleWork?.cancel(); idleWork = nil
        if deletePartials { session?.partials.forEach { try? FileManager.default.removeItem(at: $0) } }
        if session != nil, deletePartials {
            // A pending prompt for this session is no longer valid.
            DispatchQueue.main.async { self.onCancelled?() }
        }
        session = nil
    }

    // MARK: Files

    /// A safe name inside ~/Downloads: no directories, never overwriting an existing file.
    /// With a suffix (".part") the name is also kept clear of the finished file's name.
    private static func uniqueURL(for name: String, suffix: String) -> URL {
        let fm = FileManager.default
        let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var clean = (name as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        if clean.isEmpty || clean == "." || clean == ".." { clean = "LocalSend file" }
        let base = (clean as NSString).deletingPathExtension, ext = (clean as NSString).pathExtension
        func isFree(_ candidate: String) -> Bool {
            if fm.fileExists(atPath: downloads.appendingPathComponent(candidate + suffix).path) { return false }
            return suffix.isEmpty || !fm.fileExists(atPath: downloads.appendingPathComponent(candidate).path)
        }
        var candidate = clean
        var n = 1
        while !isFree(candidate) {
            candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            n += 1
        }
        return downloads.appendingPathComponent(candidate + suffix)
    }
}
