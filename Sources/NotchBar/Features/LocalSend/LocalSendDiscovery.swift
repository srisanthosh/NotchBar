import Foundation
import Network

/// Multicast UDP discovery (protocol section 3.1): announces this Mac on 224.0.0.167:53317
/// and reports every announcement it hears from other devices.
final class LocalSendDiscovery {
    static let groupAddress = "224.0.0.167"
    static let port: UInt16 = 53317

    /// Called on the main queue with a peer and its IP address.
    var onPeer: ((LSDeviceInfo, String) -> Void)?
    var onState: ((String?) -> Void)?   // an error message, or nil when healthy

    private let queue = DispatchQueue(label: "notchbar.localsend.multicast")
    private var group: NWConnectionGroup?
    private var ownFingerprint = ""

    var isRunning: Bool { group != nil }

    func start(ownFingerprint: String) {
        guard group == nil else { return }
        self.ownFingerprint = ownFingerprint
        guard let multicast = try? NWMulticastGroup(for: [.hostPort(host: NWEndpoint.Host(Self.groupAddress),
                                                                   port: NWEndpoint.Port(rawValue: Self.port)!)]) else {
            onState?("Couldn't join the LocalSend multicast group.")
            return
        }
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true   // the LocalSend app may be running on this Mac too
        let group = NWConnectionGroup(with: multicast, using: params)
        group.setReceiveHandler(maximumMessageSize: 16_384, rejectOversizedMessages: true) { [weak self] message, content, _ in
            guard let self, let content,
                  let info = try? JSONDecoder().decode(LSDeviceInfo.self, from: content),
                  info.fingerprint != self.ownFingerprint else { return }
            var address = ""
            if case let .hostPort(host, _) = message.remoteEndpoint {
                address = "\(host)".components(separatedBy: "%").first ?? ""   // drop the "%en0" scope
            }
            guard !address.isEmpty else { return }
            DispatchQueue.main.async { self.onPeer?(info, address) }
        }
        group.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                switch state {
                case .failed(let error): self?.onState?("Discovery stopped: \(error.localizedDescription)")
                case .ready: self?.onState?(nil)
                default: break
                }
            }
        }
        group.start(queue: queue)
        self.group = group
    }

    func stop() {
        group?.cancel()
        group = nil
    }

    /// `announce: true` asks others to answer us; `false` is the UDP fallback reply.
    func send(_ info: LSDeviceInfo) {
        guard let group, let data = try? JSONEncoder().encode(info) else { return }
        group.send(content: data) { _ in }
    }
}
