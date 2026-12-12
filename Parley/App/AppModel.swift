import Foundation
import Network
import ParleyCore

/// The app's stores, shared by its windows and by the actions Siri and Shortcuts run.
@MainActor
final class AppModel {
    static let shared = AppModel()

    let hosts = HostStore()
    let keys = DeviceKeyStore()
    let prompter = HostKeyPrompter(known: KnownHosts())
    let sessions = SessionStore()

    private let network = NWPathMonitor()
    private var networkChange: Task<Void, Never>?

    private init() {
        network.pathUpdateHandler = { path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in AppModel.shared.networkChanged() }
        }
        network.start(queue: .main)
    }

    /// Leaving home or turning a VPN on or off can cut off the address in use: check the
    /// connections once the network settles, so they move to one that works.
    private func networkChanged() {
        networkChange?.cancel()
        networkChange = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            // Not cancelled with this: a later change shouldn't abandon a reconnection halfway.
            Task { await sessions.resumeDropped() }
        }
    }

    func session(for host: Host) -> ChatSession {
        sessions.session(for: host, store: hosts, keys: keys, prompter: prompter)
    }

    func session(for host: Host, agent: ClaudeAgentInfo) -> ChatSession {
        sessions.session(for: host, agent: agent, store: hosts, keys: keys, prompter: prompter)
    }

    /// The server to use when a request doesn't name one: the last one opened, or else the
    /// first.
    var defaultHost: Host? {
        if let id = UserDefaults.standard.string(forKey: Self.lastHostKey).flatMap(UUID.init(uuidString:)),
            let host = hosts.host(id)
        {
            return host
        }
        return hosts.hosts.first
    }

    func noteOpened(_ host: Host) {
        UserDefaults.standard.set(host.id.uuidString, forKey: Self.lastHostKey)
    }

    private static let lastHostKey = "lastHostId"
}
