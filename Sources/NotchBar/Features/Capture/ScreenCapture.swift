import AVFoundation
import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// What a capture produced: a saved file, or why there isn't one.
struct CaptureResult: Equatable, Identifiable {
    enum Kind: Equatable {
        case screenshot
        case recording
        /// `needsPermission` adds an "Open Settings" button to the banner.
        case failure(needsPermission: Bool)
    }

    let id = UUID()
    var kind: Kind
    var fileURL: URL?
    var thumbnail: NSImage?
    var duration: TimeInterval?
    var message: String?

    var isFailure: Bool {
        if case .failure = kind { return true } else { return false }
    }

    static func == (a: CaptureResult, b: CaptureResult) -> Bool { a.id == b.id }

    static let permissionMessage = "Turn on NotchBar in Privacy & Security > Screen & System Audio Recording, then reopen NotchBar."

    static func failure(_ message: String, needsPermission: Bool = false) -> CaptureResult {
        CaptureResult(kind: .failure(needsPermission: needsPermission), message: message)
    }
}

/// Screenshots and screen recordings, started from the notch's capture button.
///
/// Nothing here runs until someone clicks: no ScreenCaptureKit call is made at launch, so
/// macOS shows no permission prompt until the first capture. A recording is written to disk by
/// the system (see `ScreenRecorder`), so the notch spends nothing while it records.
@MainActor
final class ScreenCapture: ObservableObject {
    /// When the current recording began. This is the stream's real state: set once the stream
    /// has started and cleared the moment it ends for any reason.
    @Published private(set) var recordingSince: Date?

    var isRecording: Bool { recordingSince != nil }

    /// Called with each finished capture, or the reason one failed.
    var onResult: ((CaptureResult) -> Void)?

    /// Screen recording needs macOS 15's `SCRecordingOutput`.
    static var canRecord: Bool {
        if #available(macOS 15.0, *) { return true } else { return false }
    }

    private struct Session {
        let id: UUID
        let url: URL
        let start: Date
        let recorder: AnyObject
    }

    private var session: Session?
    /// A capture is starting or its picker is open. Clicks meanwhile are ignored.
    private var isBusy = false
    private var askedForAccess = false
    private var quitObserver: NSObjectProtocol?

    init() {
        guard !Snapshotter.isRendering else { return }
        // A recording still running at quit is finished off so the movie plays.
        quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                              object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishForQuit() }
        }
    }

    // MARK: Preview

    /// Shows the recording indicator without recording, for snapshots.
    func setPreview(recordingSince: Date?) { self.recordingSince = recordingSince }

    var debugSummary: String {
        if let since = recordingSince { return "recording \(Int(Date().timeIntervalSince(since)))s" }
        return isBusy ? "busy" : "idle"
    }

    // MARK: Screenshot

    /// Captures the whole display the notch is on, without NotchBar's own windows or the cursor.
    func captureScreen() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        guard hasAccess() else { return }
        do {
            let target = try await Target.current(evenOnly: false)
            let configuration = SCStreamConfiguration()
            configuration.width = target.width
            configuration.height = target.height
            configuration.showsCursor = false
            configuration.captureResolution = .best
            let image = try await SCScreenshotManager.captureImage(contentFilter: target.filter, configuration: configuration)
            let url = CaptureFiles.uniqueURL(in: CaptureFiles.saveFolder(), prefix: "Screenshot", ext: "png", date: Date())
            // Encoding a full-resolution PNG takes a moment, so it stays off the main thread.
            let thumbnail = try await Task.detached(priority: .userInitiated) {
                try Self.writePNG(image, to: url)
                return Self.thumbnail(of: url)
            }.value
            onResult?(CaptureResult(kind: .screenshot, fileURL: url, thumbnail: thumbnail))
        } catch {
            onResult?(Self.failure(for: error, saving: "screenshot"))
        }
    }

    // MARK: Area

    /// Hands over to the system's own picker (`screencapture -i`): drag a rectangle, or press
    /// space to pick a window. Escape cancels, which leaves no file and says nothing.
    func captureArea() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        guard hasAccess() else { return }
        let url = CaptureFiles.uniqueURL(in: CaptureFiles.saveFolder(), prefix: "Screenshot", ext: "png", date: Date())
        let launched: Bool = await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-i", "-x", url.path]
            process.terminationHandler = { _ in continuation.resume(returning: true) }
            do { try process.run() } catch { continuation.resume(returning: false) }
        }
        guard launched else {
            onResult?(.failure("Couldn't open the area picker."))
            return
        }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0 else { return }  // cancelled
        let thumbnail = await Task.detached(priority: .userInitiated) { Self.thumbnail(of: url) }.value
        onResult?(CaptureResult(kind: .screenshot, fileURL: url, thumbnail: thumbnail))
    }

    // MARK: Recording

    func startRecording() async {
        guard #available(macOS 15.0, *) else {
            onResult?(.failure("Screen recording needs macOS 15 or later."))
            return
        }
        guard !isBusy, session == nil else { return }
        isBusy = true
        defer { isBusy = false }
        guard hasAccess() else { return }
        do {
            let target = try await Target.current(evenOnly: true)
            let configuration = SCStreamConfiguration()
            configuration.width = target.width
            configuration.height = target.height
            // 30 fps is plenty for a screen recording and about half the work of 60.
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            configuration.queueDepth = 5
            configuration.showsCursor = true
            configuration.capturesAudio = true
            configuration.excludesCurrentProcessAudio = true
            configuration.captureMicrophone = false

            let url = CaptureFiles.uniqueURL(in: CaptureFiles.saveFolder(), prefix: "Screen Recording", ext: "mov", date: Date())
            let id = UUID()
            let recorder = ScreenRecorder { [weak self] event in
                // Callbacks arrive on a system queue.
                Task { @MainActor in self?.handle(event, session: id) }
            }
            session = Session(id: id, url: url, start: Date(), recorder: recorder)
            do {
                try await recorder.start(filter: target.filter, configuration: configuration, url: url)
            } catch {
                session = nil
                throw error
            }
            // The stream may already have ended in the meantime (the session would be gone).
            if session?.id == id { recordingSince = session?.start }
        } catch {
            onResult?(Self.failure(for: error, saving: "recording"))
        }
    }

    /// Stops the recording. The indicator stays until the stream reports it has really stopped.
    func stopRecording() {
        guard #available(macOS 15.0, *), let recorder = session?.recorder as? ScreenRecorder else { return }
        recorder.stop()
    }

    @available(macOS 15.0, *)
    private func handle(_ event: ScreenRecorder.Event, session id: UUID) {
        guard let current = session, current.id == id else { return }
        switch event {
        case .finished:
            report(current, error: nil)
        case .failed(let message):
            recordingSince = nil
            (current.recorder as? ScreenRecorder)?.stop()
            report(current, error: message)
        case .stopped(let message):
            // Stopped from outside: macOS's own indicator, a display unplugged, access revoked.
            // The movie is usually finished a moment later, so wait for it before reporting.
            recordingSince = nil
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if self.session?.id == id { self.report(current, error: message) }
            }
        }
    }

    /// Ends the session and shows what the movie turned out to be.
    private func report(_ finished: Session, error: String?) {
        guard session?.id == finished.id else { return }
        session = nil
        recordingSince = nil
        let url = finished.url
        let elapsed = Date().timeIntervalSince(finished.start)
        Task {
            let preview = await Task.detached(priority: .userInitiated) { await Self.recordingPreview(of: url) }.value
            if let preview {
                onResult?(CaptureResult(kind: .recording, fileURL: url, thumbnail: preview.thumbnail,
                                        duration: preview.duration > 0 ? preview.duration : elapsed))
            } else {
                onResult?(.failure(error.map { "The recording couldn't be saved. \($0)" } ?? "The recording couldn't be saved."))
            }
        }
    }

    private func finishForQuit() {
        guard #available(macOS 15.0, *), let recorder = session?.recorder as? ScreenRecorder else { return }
        recorder.stopAndWait(timeout: 3)
    }

    // MARK: Access

    /// Whether NotchBar may capture the screen. If not, asks macOS once per launch and shows
    /// a banner that says where to allow it. Only called after a click.
    private func hasAccess() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        if !askedForAccess {
            askedForAccess = true
            _ = CGRequestScreenCaptureAccess()
        }
        onResult?(.failure(CaptureResult.permissionMessage, needsPermission: true))
        return false
    }

    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private static func failure(for error: Error, saving what: String) -> CaptureResult {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain, nsError.code == SCStreamError.Code.userDeclined.rawValue {
            return .failure(CaptureResult.permissionMessage, needsPermission: true)
        }
        if let error = error as? CaptureError { return .failure(error.message) }
        return .failure("Couldn't save the \(what). \(error.localizedDescription)")
    }

    // MARK: Display

    private enum CaptureError: Error {
        case noDisplay
        case cantWrite

        var message: String {
            switch self {
            case .noDisplay: return "Couldn't find the display to capture."
            case .cantWrite: return "Couldn't save the screenshot. Check the save folder."
            }
        }
    }

    /// The display the notch is on, everything on it except NotchBar's own windows, and the
    /// pixel size to capture it at.
    private struct Target {
        let filter: SCContentFilter
        let width: Int
        let height: Int

        @MainActor
        static func current(evenOnly: Bool) async throws -> Target {
            guard let screen = NotchGeometry.targetScreen(),
                  let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                throw CaptureError.noDisplay
            }
            let displayID = CGDirectDisplayID(number.uint32Value)
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw CaptureError.noDisplay
            }
            let bundleID = Bundle.main.bundleIdentifier
            let pid = ProcessInfo.processInfo.processIdentifier
            let ours = content.applications.filter { $0.processID == pid || (bundleID != nil && $0.bundleIdentifier == bundleID) }
            let filter = SCContentFilter(display: display, excludingApplications: ours, exceptingWindows: [])
            let mode = CGDisplayCopyDisplayMode(display.displayID)
            let size = CaptureFiles.pixelSize(modePixels: mode.map { ($0.pixelWidth, $0.pixelHeight) },
                                              points: CGSize(width: display.width, height: display.height),
                                              scale: screen.backingScaleFactor, evenOnly: evenOnly)
            return Target(filter: filter, width: size.width, height: size.height)
        }
    }

    // MARK: Files (off the main thread)

    nonisolated private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CaptureError.cantWrite
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CaptureError.cantWrite }
    }

    /// A small picture of a saved image for the banner, without decoding the whole thing.
    nonisolated private static func thumbnail(of url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 240,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width / 2, height: image.height / 2))
    }

    /// A frame and the length of a finished movie, or nil when it isn't a playable movie.
    nonisolated private static func recordingPreview(of url: URL) async -> (thumbnail: NSImage?, duration: TimeInterval)? {
        guard (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 > 0 else { return nil }
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 240)
        let time = CMTime(seconds: min(1, duration / 2), preferredTimescale: 600)
        var thumbnail: NSImage?
        if let image = try? await generator.image(at: time).image {
            thumbnail = NSImage(cgImage: image, size: NSSize(width: image.width / 2, height: image.height / 2))
        }
        return (thumbnail, duration)
    }
}
