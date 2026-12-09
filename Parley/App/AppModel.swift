import Foundation
import ParleyCore

/// The app's stores, shared by its windows and by the actions Siri and Shortcuts run.
@MainActor
final class AppModel {
    static let shared = AppModel()

    let hosts = HostStore()
    let keys = DeviceKeyStore()
    let prompter = HostKeyPrompter(known: KnownHosts())
    let sessions = SessionStore()

    private init() {}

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
