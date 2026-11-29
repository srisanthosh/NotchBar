import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Everything the LocalSend tab shows and does: who is nearby, what is staged to send, the
/// state of a transfer, and the receive switch. The protocol pieces live in the other files.
@MainActor
final class LocalSendStore: ObservableObject {
    @Published private(set) var devices: [LSDevice] = []
    @Published private(set) var staged: [LSOutgoing] = []
    @Published private(set) var phase: LSTransferPhase = .idle
    @Published private(set) var targetID: String?
    @Published private(set) var incoming: LSIncomingRequest?
    @Published private(set) var lastReceived: [URL] = []
    @Published private(set) var errorMessage: String?
    @Published private(set) var isScanning = false

    /// Receive Mode: visible to others and listening for transfers. Off until the person turns it on.
    @Published var isReceiving: Bool {
        didSet {
            guard isReceiving != oldValue else { return }
            UserDefaults.standard.set(isReceiving, forKey: "localSendReceiving")
            if isReceiving { errorMessage = nil }
            apply()
        }
    }
    @Published var useCustomAlias: Bool {
        didSet { UserDefaults.standard.set(useCustomAlias, forKey: "localSendUseCustomAlias"); aliasChanged() }
    }
    @Published var customAlias: String {
        didSet { UserDefaults.standard.set(customAlias, forKey: "localSendCustomAlias") }
    }

    // Set by NotchViewModel.
    /// Asks the notch to show the accept/decline prompt. Returns false when it can't (the tab is hidden).
    var onIncomingRequest: (() -> Bool)?
    /// Keeps the notch from closing while a file chooser is up.
    var holdOpen: ((Bool) -> Void)?
    var toast: ((String) -> Void)?

    private lazy var identity = LocalSendIdentity()
    private lazy var server = LocalSendServer(identity: identity)
    private let discovery = LocalSendDiscovery()
    private var panelVisible = false
    private var sendTask: Task<Void, Never>?
    private var activeClient: LocalSendClient?
    private var resetWork: DispatchWorkItem?

    var effectiveAlias: String { LocalSendIdentity.alias() }
    var defaultAlias: String { LocalSendIdentity.defaultAlias }
    var target: LSDevice? { devices.first { $0.id == targetID } }

    init() {
        let d = UserDefaults.standard
        isReceiving = d.bool(forKey: "localSendReceiving")
        useCustomAlias = d.bool(forKey: "localSendUseCustomAlias")
        customAlias = d.string(forKey: "localSendCustomAlias") ?? ""
    }

    // MARK: Lifecycle

    /// Called once at launch: brings Receive Mode back if it was on.
    func start() {
        _ = identity   // makes the certificate now, the first time, rather than when the tab first opens
        wireServer()
        discovery.onPeer = { [weak self] info, ip in MainActor.assumeIsolated { self?.handlePeer(info, ip: ip) } }
        discovery.onState = { [weak self] message in MainActor.assumeIsolated { self?.reportError(message) } }
        apply()
    }

    /// The panel is on screen: look for devices while it is.
    func setPanelVisible(_ visible: Bool) {
        guard panelVisible != visible else { return }
        panelVisible = visible
        apply()
    }

    private func apply() {
        if isReceiving { server.start() } else { server.stop() }
        if isReceiving || panelVisible {
            discovery.start(ownFingerprint: identity.fingerprint)
            announce()
        } else {
            discovery.stop()
        }
        if !isReceiving { incoming = nil }
    }

    private func wireServer() {
        server.onRequest = { [weak self] request in MainActor.assumeIsolated { self?.present(request) } }
        server.onProgress = { [weak self] alias, fraction in
            MainActor.assumeIsolated { if self?.phase.isReceivingPhase == true { self?.phase = .receiving(alias, fraction) } }
        }
        server.onFinished = { [weak self] sender, files, text in MainActor.assumeIsolated { self?.received(from: sender, files: files, text: text) } }
        server.onCancelled = { [weak self] in
            MainActor.assumeIsolated {
                self?.incoming = nil
                if self?.phase.isReceivingPhase == true { self?.phase = .idle }
            }
        }
        server.onState = { [weak self] message in MainActor.assumeIsolated { self?.reportError(message) } }
        server.onRegister = { [weak self] info, ip in MainActor.assumeIsolated { self?.upsert(info, ip: ip) } }
    }

    private func reportError(_ message: String?) {
        guard let message else { return }
        // Receive Mode that can't listen is not receiving, so the switch shouldn't claim it is.
        let failedToListen = message.hasPrefix("Couldn't listen") || message.hasPrefix("Couldn't start")
        if failedToListen && isReceiving { isReceiving = false }
        errorMessage = message
    }

    // MARK: Discovery

    func announce() {
        discovery.send(identity.info(announce: true))
        // UDP can drop a packet, so ask twice more shortly after.
        for delay in [1.5, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated { if self?.discovery.isRunning == true { self?.discovery.send(self!.identity.info(announce: true)) } }
            }
        }
    }

    /// Multicast is blocked on some networks (guest Wi-Fi, some routers): scan the subnet instead.
    func scanNetwork() {
        guard !isScanning else { return }
        isScanning = true
        let me = identity.info(announce: nil)
        Task {
            await LocalSendClient.scanLocalNetworks(me: me, identity: identity.secIdentity) { [weak self] info, ip in
                MainActor.assumeIsolated { self?.upsert(info, ip: ip) }
            }
            self.isScanning = false
        }
    }

    func refresh() {
        announce()
        scanNetwork()
    }

    private func handlePeer(_ info: LSDeviceInfo, ip: String) {
        upsert(info, ip: ip)
        // An announcement asks for an answer. Only a Mac that is receiving answers, so a Mac
        // that isn't stays out of other people's lists.
        guard info.announce == true, isReceiving, let device = devices.first(where: { $0.id == info.fingerprint }) else { return }
        let me = identity.info(announce: nil)
        let announceReply = identity.info(announce: false)
        Task {
            let ok = await LocalSendClient(expectedFingerprint: device.info.fingerprint, identity: identity.secIdentity).register(with: device, me: me)
            if !ok { self.discovery.send(announceReply) }   // protocol: fall back to a UDP reply
        }
    }

    private func upsert(_ info: LSDeviceInfo, ip: String) {
        guard !info.fingerprint.isEmpty, info.fingerprint != identity.fingerprint else { return }
        var peer = info
        if peer.port == nil { peer.port = LocalSendIdentity.defaultPort }
        let device = LSDevice(info: peer, address: ip, lastSeen: Date())
        if let i = devices.firstIndex(where: { $0.id == device.id }) { devices[i] = device } else { devices.append(device) }
        devices.sort { $0.alias.localizedCaseInsensitiveCompare($1.alias) == .orderedAscending }
    }

    // MARK: Staging

    func stage(_ items: [LSOutgoing]) {
        guard !items.isEmpty else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { staged.append(contentsOf: items) }
        if case .done = phase { phase = .idle }
    }

    func unstage(_ item: LSOutgoing) {
        withAnimation(.easeOut(duration: 0.15)) { staged.removeAll { $0.id == item.id } }
    }

    func clearStaged() { withAnimation(.easeOut(duration: 0.15)) { staged = [] } }

    func stageClipboardText() {
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            toast?("The clipboard has no text.")
            return
        }
        stage([LSOutgoing(source: .text(text), name: "message.txt", size: Int64(text.utf8.count), mime: "text/plain")])
    }

    /// The "click to browse" chooser. The notch stays open while it's up.
    func pickFiles() async {
        holdOpen?(true)
        defer { holdOpen?(false) }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.prompt = "Stage"
        // The notch floats above the main menu, so the chooser has to float above the notch.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 5)
        let urls: [URL] = await withCheckedContinuation { continuation in
            panel.begin { response in continuation.resume(returning: response == .OK ? panel.urls : []) }
        }
        stage(urls.flatMap(Self.outgoing(from:)))
    }

    /// Reads whatever was dropped: files, folders (sent file by file) or text.
    func loadDropped(_ providers: [NSItemProvider]) async -> [LSOutgoing] {
        var result: [LSOutgoing] = []
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                let url: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                        if let data = item as? Data { continuation.resume(returning: URL(dataRepresentation: data, relativeTo: nil)) }
                        else if let url = item as? URL { continuation.resume(returning: url) }
                        else { continuation.resume(returning: nil) }
                    }
                }
                if let url { result.append(contentsOf: Self.outgoing(from: url)) }
            } else if provider.canLoadObject(ofClass: NSString.self) {
                let text: String? = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: NSString.self) { object, _ in continuation.resume(returning: object as? String) }
                }
                if let text, !text.isEmpty {
                    result.append(LSOutgoing(source: .text(text), name: "message.txt", size: Int64(text.utf8.count), mime: "text/plain"))
                }
            }
        }
        return result
    }

    private nonisolated static func outgoing(from url: URL) -> [LSOutgoing] {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }
        func item(_ file: URL, name: String) -> LSOutgoing? {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), values.isRegularFile == true else { return nil }
            let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            return LSOutgoing(source: .file(file), name: name, size: Int64(values.fileSize ?? 0), mime: mime)
        }
        if !isDirectory.boolValue { return item(url, name: url.lastPathComponent).map { [$0] } ?? [] }
        // A folder goes as its files, named by their path inside it, like the LocalSend app does.
        let parent = url.deletingLastPathComponent().path + "/"
        guard let walker = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return [] }
        return walker.compactMap { ($0 as? URL).flatMap { file in item(file, name: String(file.path.dropFirst(parent.count))) } }
    }

    // MARK: Sending

    /// A tap on a device. With nothing staged it asks for files first.
    func tap(_ device: LSDevice) {
        guard !phase.isBusy else { return }
        targetID = device.id
        if staged.isEmpty {
            Task {
                await pickFiles()
                if !staged.isEmpty { send(to: device) }
            }
        } else {
            send(to: device)
        }
    }

    /// Files dropped on the dropzone: staged, and sent at once when a device is already chosen.
    func dropped(_ items: [LSOutgoing]) {
        stage(items)
        if let target, !items.isEmpty { send(to: target) }
    }

    /// Files dropped on a device's own pill.
    func dropped(_ items: [LSOutgoing], on device: LSDevice) {
        targetID = device.id
        stage(items)
        if !items.isEmpty { send(to: device) }
    }

    func send(to device: LSDevice) {
        guard !phase.isBusy, !staged.isEmpty else { return }
        let items = staged
        let client = LocalSendClient(expectedFingerprint: device.info.fingerprint, identity: identity.secIdentity)
        let me = identity.info(announce: nil)
        activeClient = client
        resetWork?.cancel()
        phase = .waiting(device.alias)
        sendTask = Task {
            do {
                try await client.send(items, to: device, from: me, accepted: { [weak self] in
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.phase = .sending(device.alias, 0) } }
                }, report: { [weak self] fraction in
                    DispatchQueue.main.async { MainActor.assumeIsolated {
                        if case .sending = self?.phase { self?.phase = .sending(device.alias, fraction) }
                    } }
                })
                self.staged = []
                self.finish(.done("Sent to \(device.alias)"))
            } catch is CancellationError {
                self.finish(.idle)
            } catch let error as URLError where error.code == .cancelled {
                self.finish(.idle)
            } catch {
                if case LocalSendClient.SendError.unreachable = error { self.devices.removeAll { $0.id == device.id }; self.targetID = nil }
                self.finish(.failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
            }
            self.activeClient = nil
        }
    }

    func clearFailure() { if case .failed = phase { phase = .idle } }

    func cancelSend() {
        guard let client = activeClient else { return }
        sendTask?.cancel()
        Task { await client.cancel() }
    }

    private func finish(_ result: LSTransferPhase) {
        phase = result
        if case .done = result { targetID = nil }
        guard result != .idle else { return }
        resetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { if self?.phase.isBusy == false { self?.phase = .idle } }
        }
        resetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    // MARK: Receiving

    private func present(_ request: LSIncomingRequest) {
        incoming = request
        if onIncomingRequest?() != true { runAlert(for: request) }
    }

    func accept() {
        guard let request = incoming else { return }
        incoming = nil
        phase = .receiving(request.sender.alias, 0)
        request.decide(true)
    }

    func decline() {
        guard let request = incoming else { return }
        incoming = nil
        request.decide(false)
    }

    /// The fallback when the LocalSend tab is hidden, so a request is never silently ignored.
    private func runAlert(for request: LSIncomingRequest) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "\(request.sender.alias) \(request.summary)"
        alert.informativeText = ByteCountFormatter.string(fromByteCount: request.totalSize, countStyle: .file) + (request.files.count > 1 ? " in total." : ".")
        alert.addButton(withTitle: "Accept")
        alert.addButton(withTitle: "Decline")
        alert.runModal() == .alertFirstButtonReturn ? accept() : decline()
    }

    private func received(from sender: LSDeviceInfo, files: [URL], text: String?) {
        if let text {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            toast?("Text from \(sender.alias) copied to the clipboard.")
            finish(.done("Text from \(sender.alias) copied"))
            return
        }
        lastReceived = files
        let what = files.count == 1 ? files[0].lastPathComponent : "\(files.count) files"
        toast?("Received \(what) from \(sender.alias) in Downloads.")
        finish(.done("Received from \(sender.alias)"))
    }

    func revealReceived() {
        NSWorkspace.shared.activateFileViewerSelecting(lastReceived)
    }

    // MARK: Alias

    private func aliasChanged() {
        if discovery.isRunning { announce() }
    }

    /// The notch panel never takes the keyboard, so typing a name happens in an alert, like Match Claude's Usage.
    func promptAlias() {
        holdOpen?(true)
        defer { holdOpen?(false) }
        let field = NSTextField(string: customAlias)
        field.placeholderString = defaultAlias
        field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        let alert = NSAlert()
        alert.messageText = "Your name in LocalSend"
        alert.informativeText = "Other devices see this name. Leave the box empty or choose \"Use Mac Name\" to go back to “\(defaultAlias)”."
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Use Mac Name")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            customAlias = name
            useCustomAlias = !name.isEmpty
        case .alertSecondButtonReturn:
            useCustomAlias = false
        default: break
        }
        if useCustomAlias == false { aliasChanged() }
    }
}

private extension LSTransferPhase {
    var isReceivingPhase: Bool { if case .receiving = self { return true } else { return false } }
}
