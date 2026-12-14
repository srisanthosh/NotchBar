import AppKit
import SwiftUI

// MARK: - Header button and menu

/// The header's capture button: a menu of ways to capture, or while recording, a red stop button.
struct CaptureButton: View {
    var isRecording: Bool
    var action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            ZStack {
                if isRecording {
                    RoundedRectangle(cornerRadius: 2, style: .continuous).fill(.white).frame(width: 8, height: 8)
                } else {
                    Text(Image(systemName: "camera.viewfinder"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(hover ? 1 : 0.8))
                }
            }
            .frame(width: 24, height: 24)
            .background(Circle().fill(isRecording ? Color.red : .white.opacity(hover ? 0.18 : 0.09)))
            .contentShape(Circle())
        }
        .buttonStyle(PressableStyle())
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
        .animation(.easeOut(duration: 0.2), value: isRecording)
        .help(isRecording ? "Stop Recording" : "Screenshot or Record Screen")
    }
}

/// The menu under the capture button.
@MainActor
enum CaptureMenu {
    static func show(vm: NotchViewModel) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        // The notch closes first, so it isn't in the way; each command is sent on after the
        // menu has gone.
        func run(_ work: @escaping @MainActor () -> Void) -> () -> Void {
            { DispatchQueue.main.async { MainActor.assumeIsolated(work) } }
        }
        menu.addItem(NotchMenu.Item("Capture Screen", handler: run { vm.captureScreen() }))
        menu.addItem(NotchMenu.Item("Capture Area", handler: run { vm.captureArea() }))
        menu.addItem(.separator())
        if ScreenCapture.canRecord {
            menu.addItem(NotchMenu.Item("Record Screen", handler: run { vm.toggleRecording() }))
        } else {
            menu.addItem(NotchMenu.Item("Record Screen (Requires macOS 15)", enabled: false) {})
        }
        menu.addItem(.separator())
        menu.addItem(NotchMenu.Item("Open Captures Folder") {
            NSWorkspace.shared.open(CaptureFiles.saveFolder())
        })

        vm.isMenuOpen = true
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        vm.isMenuOpen = false
    }
}

// MARK: - Closed notch

/// A red dot that pulses with Core Animation, so the window server runs the pulse and a
/// recording that lasts an hour costs NotchBar no CPU. (A SwiftUI repeating animation would
/// redraw every frame.) Image renders can't draw layers, so snapshots get a still dot.
struct RecordingDot: View {
    var size: CGFloat = 8

    var body: some View {
        if Snapshotter.isRendering {
            Circle().fill(Color.red).frame(width: size, height: size)
        } else {
            PulsingDot(size: size).frame(width: size, height: size)
        }
    }

    private struct PulsingDot: NSViewRepresentable {
        let size: CGFloat

        func makeNSView(context: Context) -> DotView { DotView(size: size) }
        func updateNSView(_ view: DotView, context: Context) {}

        final class DotView: NSView {
            private let dot = CALayer()

            init(size: CGFloat) {
                super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
                wantsLayer = true
                dot.frame = CGRect(x: 0, y: 0, width: size, height: size)
                dot.cornerRadius = size / 2
                dot.backgroundColor = NSColor.systemRed.cgColor
                layer?.addSublayer(dot)
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 1
                pulse.toValue = 0.3
                pulse.duration = 0.8
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                dot.add(pulse, forKey: "pulse")
            }

            required init?(coder: NSCoder) { nil }
        }
    }
}

/// The closed notch's left side while recording: a pulsing dot and how long it has run. The
/// clock is a system-driven timer style, so NotchBar has no timer of its own ticking.
struct RecordingWing: View {
    let since: Date

    var body: some View {
        HStack(spacing: 5) {
            RecordingDot(size: 8)
            Text(since, style: .timer)
                .font(.system(size: 12, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .fixedSize()
        }
        .help("Stop Recording")
    }
}

// MARK: - Banner

/// The banner under the closed notch after a capture, or when one couldn't be made.
struct CaptureBanner: View {
    let result: CaptureResult
    let onDismiss: () -> Void
    @State private var copied = false

    var body: some View {
        HStack(spacing: 10) {
            leading
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
                    .lineLimit(isFailure ? 3 : 1)
                    .fixedSize(horizontal: false, vertical: isFailure)
            }
            Spacer(minLength: 8)
            buttons
            CircleIconButton(systemName: "xmark", size: 24, iconSize: 9.5, help: "Dismiss", action: onDismiss)
        }
        .foregroundStyle(.white)
    }

    private var isFailure: Bool { result.isFailure }

    private var title: String {
        switch result.kind {
        case .screenshot: return "Screenshot Saved"
        case .recording: return "Recording Saved"
        case .failure(let needsPermission): return needsPermission ? "Screen Recording Needed" : "Capture Failed"
        }
    }

    private var subtitle: String {
        switch result.kind {
        case .failure: return result.message ?? "Something went wrong."
        case .screenshot: return folderName
        case .recording:
            guard let duration = result.duration else { return folderName }
            return "\(CaptureFiles.durationLabel(duration)) · \(folderName)"
        }
    }

    private var folderName: String { result.fileURL?.deletingLastPathComponent().lastPathComponent ?? "" }

    @ViewBuilder private var leading: some View {
        if isFailure {
            Text(Image(systemName: "exclamationmark.triangle.fill"))
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.black)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Color.timerOrange))
        } else if let thumbnail = result.thumbnail {
            Image(nsImage: thumbnail)
                .resizable().scaledToFill()
                .frame(width: 54, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(.white.opacity(0.18), lineWidth: 0.5))
        } else {
            Text(Image(systemName: result.kind == .recording ? "video.fill" : "photo"))
                .font(.system(size: 13, weight: .bold))
                .frame(width: 54, height: 34)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.white.opacity(0.12)))
        }
    }

    @ViewBuilder private var buttons: some View {
        switch result.kind {
        case .failure(let needsPermission):
            if needsPermission { pill("Open Settings", icon: "gearshape.fill", filled: true) { ScreenCapture.openPrivacySettings() } }
        default:
            if let url = result.fileURL {
                pill(copied ? "Copied" : "Copy", icon: copied ? "checkmark" : "doc.on.doc") {
                    CaptureClipboard.copy(result)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                }
                CircleIconButton(systemName: "folder", size: 26, iconSize: 11, help: "Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
        }
    }

    private func pill(_ title: String, icon: String, filled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(Image(systemName: icon)).font(.system(size: 10, weight: .semibold))
                Text(title).font(.system(size: 12, weight: .semibold)).fixedSize()
            }
            .foregroundStyle(filled ? Color.black : .white)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(Capsule().fill(filled ? Color.white : .white.opacity(0.14)))
            .contentShape(Capsule())
        }
        .buttonStyle(PressableStyle(scale: 0.92))
    }
}

/// What "Copy" puts on the pasteboard.
@MainActor
enum CaptureClipboard {
    /// The file itself, so it pastes into Finder and attaches to messages, plus the picture
    /// for a screenshot so it pastes into image editors and documents.
    static func copy(_ result: CaptureResult) {
        guard let url = result.fileURL else { return }
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        if result.kind == .screenshot, let data = try? Data(contentsOf: url) {
            item.setData(data, forType: .png)
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }
}
