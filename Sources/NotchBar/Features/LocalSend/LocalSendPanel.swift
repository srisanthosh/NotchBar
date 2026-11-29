import SwiftUI
import UniformTypeIdentifiers

/// LocalSend's dark green and teal, so the tab reads as LocalSend inside the black notch.
enum LSTheme {
    static let surfaceTop = Color(red: 0.035, green: 0.17, blue: 0.155)
    static let surfaceBottom = Color(red: 0.02, green: 0.095, blue: 0.1)
    static let card = Color(red: 0.07, green: 0.27, blue: 0.235)
    static let accent = Color(red: 0.2, green: 0.78, blue: 0.58)
    static let accentDeep = Color(red: 0.0, green: 0.55, blue: 0.5)
    static let mint = Color(red: 0.82, green: 0.97, blue: 0.9)
    static let muted = Color(red: 0.56, green: 0.78, blue: 0.7)
    static let warning = Color(red: 1, green: 0.62, blue: 0.4)
    static let corner: CGFloat = 22
}

/// The LocalSend tab: a dropzone on the left, nearby devices on the right, and the receive
/// switch and name in the header.
struct LocalSendPanel: View {
    @ObservedObject var store: LocalSendStore
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 8) {
            header
            HStack(spacing: 10) {
                dropzone.frame(maxWidth: .infinity, maxHeight: .infinity)
                DeviceList(store: store).frame(width: 196)
            }
            .frame(maxHeight: .infinity)
        }
        .padding(.horizontal, 10).padding(.top, 8).padding(.bottom, 10)
        .background(
            RoundedRectangle(cornerRadius: LSTheme.corner, style: .continuous)
                .fill(LinearGradient(colors: [LSTheme.surfaceTop, LSTheme.surfaceBottom], startPoint: .top, endPoint: .bottom))
        )
        .overlay(RoundedRectangle(cornerRadius: LSTheme.corner, style: .continuous).stroke(LSTheme.accent.opacity(0.18), lineWidth: 0.5))
        .overlay { if let request = store.incoming { IncomingCard(store: store, request: request) } }
        .clipShape(RoundedRectangle(cornerRadius: LSTheme.corner, style: .continuous))
        .animation(.spring(response: 0.32, dampingFraction: 0.85), value: store.incoming?.id)
        .onAppear { store.setPanelVisible(true) }
        .onDisappear { store.setPanelVisible(false) }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "paperplane.fill")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(LSTheme.surfaceBottom)
                .frame(width: 22, height: 22)
                .background(Circle().fill(LSTheme.accent))
            VStack(alignment: .leading, spacing: 0) {
                Text("LocalSend").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(LSTheme.mint)
                statusLine
            }
            Spacer(minLength: 8)
            AliasChip(store: store)
            ReceiveToggle(store: store)
        }
        .frame(height: 26)
    }

    @ViewBuilder private var statusLine: some View {
        if let error = store.errorMessage {
            Text(error).font(.system(size: 9.5, weight: .medium)).foregroundStyle(LSTheme.warning).lineLimit(1)
                .help(error)
        } else {
            HStack(spacing: 4) {
                Circle().fill(store.isReceiving ? LSTheme.accent : LSTheme.muted.opacity(0.4)).frame(width: 5, height: 5)
                Text(store.isReceiving ? "Visible as \(store.effectiveAlias)" : "Hidden. Turn on Receive to be found.")
                    .font(.system(size: 9.5, weight: .medium)).foregroundStyle(LSTheme.muted).lineLimit(1)
            }
        }
    }

    // MARK: Dropzone

    private var dropzone: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return ZStack {
            shape.fill(LSTheme.accent.opacity(dropTargeted ? 0.18 : 0.06))
            shape.strokeBorder(LSTheme.accent.opacity(dropTargeted ? 0.95 : 0.4), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
            dropContent.padding(10)
        }
        .contentShape(shape)
        .onTapGesture {
            if case .failed = store.phase { store.clearFailure() }
            else if !store.phase.isBusy && store.staged.isEmpty { Task { await store.pickFiles() } }
        }
        .onDrop(of: [UTType.fileURL, UTType.plainText], isTargeted: $dropTargeted) { providers in
            Task { @MainActor in
                let items = await store.loadDropped(providers)
                store.dropped(items)
            }
            return true
        }
        .scaleEffect(dropTargeted ? 1.01 : 1)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: dropTargeted)
        .help("Drop files here, or click to choose")
    }

    @ViewBuilder private var dropContent: some View {
        switch store.phase {
        case .waiting(let alias):
            status(icon: nil, title: "Waiting for \(alias)…", detail: "Accept the transfer on that device.", progress: nil, cancel: true)
        case .sending(let alias, let fraction):
            status(icon: nil, title: "Sending to \(alias)", detail: "\(Int(fraction * 100))%", progress: fraction, cancel: true)
        case .receiving(let alias, let fraction):
            status(icon: nil, title: "Receiving from \(alias)", detail: "\(Int(fraction * 100))%", progress: fraction, cancel: false)
        case .done(let text):
            VStack(spacing: 6) {
                status(icon: "checkmark.circle.fill", title: text, detail: nil, progress: nil, cancel: false)
                if !store.lastReceived.isEmpty && text.hasPrefix("Received") {
                    Button("Show in Finder") { store.revealReceived() }.buttonStyle(MintButtonStyle())
                }
            }
        case .failed(let message):
            status(icon: "exclamationmark.triangle.fill", title: message, detail: "Click to try again.", progress: nil, cancel: false, tint: LSTheme.warning)
        case .idle:
            if store.staged.isEmpty { prompt } else { stagedList }
        }
    }

    private var prompt: some View {
        VStack(spacing: 7) {
            Image(systemName: "arrow.up.doc.fill").font(.system(size: 24, weight: .medium)).foregroundStyle(LSTheme.accent)
            Text("Drop files here or click to browse")
                .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(LSTheme.mint)
            Button { store.stageClipboardText() } label: {
                Label("Send clipboard text", systemImage: "doc.on.clipboard").font(.system(size: 10.5, weight: .medium))
            }
            .buttonStyle(MintButtonStyle())
        }
    }

    private var stagedList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                LSLabel(text: "Ready to send")
                Spacer()
                Button("Add") { Task { await store.pickFiles() } }.buttonStyle(MintButtonStyle())
                Button("Clear") { store.clearStaged() }.buttonStyle(MintButtonStyle())
            }
            ForEach(store.staged.prefix(3)) { item in StagedRow(item: item) { store.unstage(item) } }
            if store.staged.count > 3 {
                Text("+ \(store.staged.count - 3) more").font(.system(size: 10.5)).foregroundStyle(LSTheme.muted)
            }
            Spacer(minLength: 0)
            Text(store.target.map { "Sending to \($0.alias)…" } ?? "Choose a device on the right to send.")
                .font(.system(size: 10.5, weight: .medium)).foregroundStyle(LSTheme.muted)
        }
    }

    private func status(icon: String?, title: String, detail: String?, progress: Double?, cancel: Bool, tint: Color = LSTheme.accent) -> some View {
        VStack(spacing: 6) {
            if let icon { Image(systemName: icon).font(.system(size: 22)).foregroundStyle(tint) }
            else if progress == nil { ProgressView().controlSize(.small).tint(tint) }
            Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(LSTheme.mint).lineLimit(2).multilineTextAlignment(.center)
            if let progress {
                Capsule().fill(LSTheme.mint.opacity(0.15)).frame(height: 5)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in Capsule().fill(tint).frame(width: max(5, geo.size.width * progress)) }
                    }
                    .frame(maxWidth: 240)
            }
            if let detail { Text(detail).font(.system(size: 10.5, weight: .medium).monospacedDigit()).foregroundStyle(LSTheme.muted) }
            if cancel { Button("Cancel") { store.cancelSend() }.buttonStyle(MintButtonStyle()) }
        }
    }
}

// MARK: - Header controls

/// The Receive Mode switch.
private struct ReceiveToggle: View {
    @ObservedObject var store: LocalSendStore

    var body: some View {
        HStack(spacing: 6) {
            Text("Receive").font(.system(size: 11, weight: .semibold)).foregroundStyle(store.isReceiving ? LSTheme.mint : LSTheme.muted)
            Toggle("", isOn: $store.isReceiving)
                .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(LSTheme.accent)
        }
        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 3)
        .background(Capsule().fill(store.isReceiving ? LSTheme.accent.opacity(0.2) : LSTheme.card.opacity(0.6)))
        .help("Let other LocalSend devices find this Mac and send to it")
    }
}

/// The name other devices see. Click to change it (opt-in; the Mac's name is the default).
private struct AliasChip: View {
    @ObservedObject var store: LocalSendStore
    @State private var hover = false

    var body: some View {
        Button { store.promptAlias() } label: {
            HStack(spacing: 5) {
                Image(systemName: "person.text.rectangle").font(.system(size: 10, weight: .semibold))
                Text(store.effectiveAlias).font(.system(size: 11, weight: .medium)).lineLimit(1).truncationMode(.tail)
                if store.useCustomAlias { Image(systemName: "pencil").font(.system(size: 8, weight: .bold)).opacity(0.7) }
            }
            .foregroundStyle(LSTheme.mint.opacity(hover ? 1 : 0.8))
            .padding(.horizontal, 9).frame(height: 24).frame(maxWidth: 170)
            .background(Capsule().fill(LSTheme.card.opacity(hover ? 0.9 : 0.6)))
            .contentShape(Capsule())
        }
        .buttonStyle(PressableStyle(scale: 0.95))
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
        .help(store.useCustomAlias ? "Your custom LocalSend name. Click to change." : "Using this Mac's name. Click to set your own.")
    }
}

// MARK: - Devices

private struct DeviceList: View {
    @ObservedObject var store: LocalSendStore

    private var pills: some View {
        VStack(spacing: 5) {
            ForEach(store.devices) { device in
                DevicePill(store: store, device: device)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                LSLabel(text: "Nearby")
                Spacer()
                Button { store.refresh() } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(LSTheme.muted)
                        .rotationEffect(.degrees(store.isScanning ? 360 : 0))
                        .animation(store.isScanning ? .linear(duration: 1).repeatForever(autoreverses: false) : .default, value: store.isScanning)
                        .frame(width: 18, height: 18).contentShape(Circle())
                }
                .buttonStyle(PressableStyle())
                .help("Look again, including a scan of this network")
            }
            if store.devices.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "wifi").font(.system(size: 16)).foregroundStyle(LSTheme.muted.opacity(0.6))
                    Text("No devices yet").font(.system(size: 11, weight: .semibold)).foregroundStyle(LSTheme.mint.opacity(0.8))
                    Text("Open LocalSend on another device on this network.")
                        .font(.system(size: 9.5)).foregroundStyle(LSTheme.muted).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if Snapshotter.isRendering {
                pills.frame(maxHeight: .infinity, alignment: .top)
            } else {
                ScrollView(.vertical, showsIndicators: false) { pills }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(LSTheme.card.opacity(0.35)))
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: store.devices)
    }
}

/// One nearby device, as a small pill: its icon and its (truncated) name.
private struct DevicePill: View {
    @ObservedObject var store: LocalSendStore
    let device: LSDevice
    @State private var hover = false
    @State private var dropTargeted = false

    private var selected: Bool { store.targetID == device.id }
    private var busy: Bool { selected && store.phase.isBusy }

    var body: some View {
        Button { store.tap(device) } label: {
            HStack(spacing: 6) {
                Image(systemName: device.platform.symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(selected ? LSTheme.surfaceBottom : LSTheme.accent)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(selected ? LSTheme.accent : LSTheme.accent.opacity(0.15)))
                Text(device.alias)
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(LSTheme.mint)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                if busy { ProgressView().controlSize(.mini).tint(LSTheme.accent) }
            }
            .padding(.leading, 4).padding(.trailing, 9).frame(height: 28)
            .background(Capsule().fill(selected ? LSTheme.accent.opacity(0.28) : LSTheme.card.opacity(hover || dropTargeted ? 0.95 : 0.55)))
            .overlay(Capsule().stroke(LSTheme.accent.opacity(selected || dropTargeted ? 0.9 : 0), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(PressableStyle(scale: 0.95))
        .disabled(store.phase.isBusy)
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hover = h } }
        .onDrop(of: [UTType.fileURL, UTType.plainText], isTargeted: $dropTargeted) { providers in
            Task { @MainActor in
                let items = await store.loadDropped(providers)
                store.dropped(items, on: device)
            }
            return true
        }
        .help("Send to \(device.alias)")
    }
}

// MARK: - Staged files, incoming prompt, buttons

private struct StagedRow: View {
    let item: LSOutgoing
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 7) {
            icon.frame(width: 18, height: 18)
            Text(item.name).font(.system(size: 11.5, weight: .medium)).foregroundStyle(LSTheme.mint).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                .font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(LSTheme.muted)
            Button(action: remove) {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(LSTheme.muted)
                    .frame(width: 16, height: 16).contentShape(Circle())
            }
            .buttonStyle(PressableStyle())
        }
        .padding(.horizontal, 8).frame(height: 24)
        .background(Capsule().fill(LSTheme.card.opacity(0.6)))
    }

    @ViewBuilder private var icon: some View {
        switch item.source {
        case .file(let url): Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable()
        case .text: Image(systemName: "text.alignleft").foregroundStyle(LSTheme.accent)
        }
    }
}

/// Accept or decline a transfer someone is offering this Mac.
private struct IncomingCard: View {
    @ObservedObject var store: LocalSendStore
    let request: LSIncomingRequest

    var body: some View {
        ZStack {
            Rectangle().fill(LSTheme.surfaceBottom.opacity(0.88))
            VStack(spacing: 9) {
                HStack(spacing: 8) {
                    Image(systemName: LSPlatform(model: request.sender.deviceModel, type: request.sender.deviceType).symbol)
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(LSTheme.surfaceBottom)
                        .frame(width: 28, height: 28).background(Circle().fill(LSTheme.accent))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(request.sender.alias) \(request.summary)")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(LSTheme.mint).lineLimit(1)
                        Text(detail).font(.system(size: 10.5)).foregroundStyle(LSTheme.muted).lineLimit(1)
                    }
                }
                HStack(spacing: 8) {
                    Button("Decline") { store.decline() }.buttonStyle(MintButtonStyle())
                    Button("Accept") { store.accept() }.buttonStyle(MintButtonStyle(prominent: true))
                }
            }
        }
        .transition(.opacity)
    }

    private var detail: String {
        let size = ByteCountFormatter.string(fromByteCount: request.totalSize, countStyle: .file)
        if let preview = request.files.first?.preview, request.files.count == 1 { return preview.replacingOccurrences(of: "\n", with: " ") }
        return request.files.count > 1 ? "\(request.files.count) files, \(size). Saved to Downloads." : "\(size). Saved to Downloads."
    }
}

private struct MintButtonStyle: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(prominent ? LSTheme.surfaceBottom : LSTheme.mint)
            .padding(.horizontal, 12).frame(height: 24)
            .background(Capsule().fill(prominent ? LSTheme.accent : LSTheme.card.opacity(0.9)))
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

/// Small section label in LocalSend's muted green.
private struct LSLabel: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(.system(size: 9.5, weight: .semibold)).kerning(0.6).foregroundStyle(LSTheme.muted)
    }
}
