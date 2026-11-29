import Foundation
import Security
import CryptoKit
import AppKit

/// This Mac's LocalSend identity: alias, fingerprint, and the self-signed TLS certificate.
///
/// In HTTPS mode the protocol defines the fingerprint as the SHA-256 of the certificate, so
/// the certificate is created once and reused. It is made with the `openssl` that ships in
/// macOS and imported through Security.framework, so no third-party code is needed.
final class LocalSendIdentity {
    static let defaultPort = 53317

    /// The alias is the Mac's name unless the user opted into their own.
    static var defaultAlias: String { Host.current().localizedName ?? ProcessInfo.processInfo.hostName }

    static func alias() -> String {
        let d = UserDefaults.standard
        if d.bool(forKey: "localSendUseCustomAlias") {
            let custom = (d.string(forKey: "localSendCustomAlias") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty { return custom }
        }
        return defaultAlias
    }

    private(set) var secIdentity: SecIdentity?
    private(set) var fingerprint: String
    /// False when the certificate couldn't be made: LocalSend then falls back to plain HTTP,
    /// which the protocol allows (the fingerprint is then just a random string).
    var usesTLS: Bool { secIdentity != nil }

    init() {
        fingerprint = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        loadOrCreate()
    }

    // MARK: Certificate

    private static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("NotchBar/LocalSend", isDirectory: true)
    }

    private func loadOrCreate() {
        let fm = FileManager.default
        let dir = Self.folder
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let p12 = dir.appendingPathComponent("identity-v3.p12")
        if !fm.fileExists(atPath: p12.path) { Self.generate(into: dir, p12: p12) }
        guard let data = try? Data(contentsOf: p12) else { return }
        let options: [String: Any] = [kSecImportExportPassphrase as String: "notchbar-localsend"]
        var items: CFArray?
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
              let first = (items as? [[String: Any]])?.first,
              let raw = first[kSecImportItemIdentity as String] else { return }
        let identity = raw as! SecIdentity   // CF type, the cast always succeeds
        var cert: SecCertificate?
        SecIdentityCopyCertificate(identity, &cert)
        guard let cert else { return }
        secIdentity = identity
        let der = SecCertificateCopyData(cert) as Data
        fingerprint = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    private static func generate(into dir: URL, p12: URL) {
        let key = dir.appendingPathComponent("key.pem"), crt = dir.appendingPathComponent("cert.pem")
        func run(_ args: [String]) -> Bool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { return false }
            p.waitUntilExit()
            return p.terminationStatus == 0
        }
        let ok = run(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key.path, "-out", crt.path,
                      "-days", "3650", "-subj", "/CN=LocalSend User/O=NotchBar",
                      "-addext", "basicConstraints=critical,CA:FALSE",
                      "-addext", "keyUsage=critical,digitalSignature,keyEncipherment",
                      "-addext", "extendedKeyUsage=serverAuth,clientAuth",
                      "-addext", "subjectAltName=DNS:localhost"])
            && run(["pkcs12", "-export", "-inkey", key.path, "-in", crt.path, "-out", p12.path, "-passout", "pass:notchbar-localsend"])
        try? FileManager.default.removeItem(at: key)   // the key now lives only inside the .p12
        try? FileManager.default.removeItem(at: crt)
        if !ok { try? FileManager.default.removeItem(at: p12) }
    }

    // MARK: Info

    func info(announce: Bool?, download: Bool = false) -> LSDeviceInfo {
        LSDeviceInfo(alias: Self.alias(), version: "2.1", deviceModel: "macOS", deviceType: .desktop, fingerprint: fingerprint,
                     port: Self.defaultPort, protocol: usesTLS ? "https" : "http", download: download, announce: announce)
    }
}
