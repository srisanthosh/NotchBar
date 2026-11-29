import Foundation

// MARK: - Protocol DTOs (LocalSend v2.1 / v2.2)

enum LSDeviceType: String, Codable {
    case mobile, desktop, web, headless, server
}

/// The `info` / announcement / register body. Unknown extra keys are ignored on decode.
struct LSDeviceInfo: Codable, Equatable {
    var alias: String
    var version: String = "2.1"
    var deviceModel: String?
    var deviceType: LSDeviceType?
    var fingerprint: String
    var port: Int?
    var `protocol`: String?
    var download: Bool?
    var announce: Bool?

    // Be forgiving with peers that send an unknown deviceType.
    init(alias: String, version: String = "2.1", deviceModel: String?, deviceType: LSDeviceType?, fingerprint: String,
         port: Int?, protocol: String?, download: Bool?, announce: Bool?) {
        self.alias = alias; self.version = version; self.deviceModel = deviceModel; self.deviceType = deviceType
        self.fingerprint = fingerprint; self.port = port; self.protocol = `protocol`; self.download = download
        self.announce = announce
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        alias = try c.decode(String.self, forKey: .alias)
        version = (try? c.decode(String.self, forKey: .version)) ?? "2.0"
        deviceModel = try? c.decodeIfPresent(String.self, forKey: .deviceModel)
        deviceType = (try? c.decodeIfPresent(String.self, forKey: .deviceType)).flatMap { LSDeviceType(rawValue: $0) } ?? .desktop
        fingerprint = (try? c.decode(String.self, forKey: .fingerprint)) ?? ""
        port = try? c.decodeIfPresent(Int.self, forKey: .port)
        `protocol` = try? c.decodeIfPresent(String.self, forKey: .`protocol`)
        download = try? c.decodeIfPresent(Bool.self, forKey: .download)
        announce = try? c.decodeIfPresent(Bool.self, forKey: .announce)
    }
}

struct LSFileMeta: Codable, Equatable {
    var id: String
    var fileName: String
    var size: Int64
    var fileType: String
    var sha256: String?
    var preview: String?
}

struct LSPrepareUploadRequest: Codable {
    var info: LSDeviceInfo
    var files: [String: LSFileMeta]
}

struct LSPrepareUploadResponse: Codable {
    var sessionId: String
    var files: [String: String]
}

// MARK: - UI models

/// What the device list shows an icon for.
enum LSPlatform {
    case mac, iPhone, windows, linux, android, web, generic

    init(model: String?, type: LSDeviceType?) {
        let m = (model ?? "").lowercased()
        if m.contains("mac") || m.contains("apple") && type == .desktop { self = .mac }
        else if m.contains("iphone") || m.contains("ipad") || m.contains("ios") { self = .iPhone }
        else if m.contains("windows") { self = .windows }
        else if m.contains("linux") || m.contains("ubuntu") || m.contains("fedora") || m.contains("debian") { self = .linux }
        else if m.contains("android") || m.contains("samsung") || m.contains("pixel") || m.contains("xiaomi") { self = .android }
        else if type == .web { self = .web }
        else if type == .mobile { self = .android }
        else { self = .generic }
    }

    /// SF Symbols only: there are no Windows/Linux/Android logos in the system set.
    var symbol: String {
        switch self {
        case .mac: return "laptopcomputer"
        case .iPhone: return "iphone"
        case .windows: return "pc"
        case .linux: return "terminal"
        case .android: return "smartphone"
        case .web: return "globe"
        case .generic: return "desktopcomputer"
        }
    }
}

struct LSDevice: Identifiable, Equatable {
    var info: LSDeviceInfo
    var address: String
    var lastSeen: Date
    var id: String { info.fingerprint }
    var alias: String { info.alias }
    var platform: LSPlatform { LSPlatform(model: info.deviceModel, type: info.deviceType) }
    var port: Int { info.port ?? 53317 }
    var scheme: String { info.protocol ?? "https" }
}

/// A file or piece of text staged for sending.
struct LSOutgoing: Identifiable, Equatable {
    enum Source: Equatable { case file(URL), text(String) }
    let id = UUID().uuidString
    var source: Source
    var name: String
    var size: Int64
    var mime: String
}

enum LSTransferPhase: Equatable {
    case idle
    case waiting(String)            // waiting for the other device to accept
    case sending(String, Double)    // device alias, 0...1
    case receiving(String, Double)
    case done(String)
    case failed(String)

    var isBusy: Bool {
        switch self { case .waiting, .sending, .receiving: return true; default: return false }
    }
}

/// An incoming offer the user has to accept or decline.
struct LSIncomingRequest: Identifiable {
    let id = UUID()
    let sender: LSDeviceInfo
    let files: [LSFileMeta]
    let decide: (Bool) -> Void

    var summary: String {
        if files.count == 1, let f = files.first {
            return f.fileType.hasPrefix("text/") && f.preview != nil ? "sent you some text" : "wants to send \(f.fileName)"
        }
        return "wants to send \(files.count) files"
    }
    var totalSize: Int64 { files.reduce(0) { $0 + $1.size } }
}
