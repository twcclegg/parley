import Foundation

/// A server Parley reaches over SSH, and where to start Claude Code on it.
struct Host: Identifiable, Codable, Hashable, Sendable {
    var id = UUID()
    var name = ""
    var hostname = ""
    /// Other addresses for the same server, such as one on a VPN. Optional so that servers
    /// saved before this existed still load.
    var otherAddresses: [String]?
    var port = 22
    var username = ""
    /// The folder Claude Code starts in. `~` is the home folder.
    var directory = "~"
    /// The `claude` executable, when it isn't on the login shell's PATH.
    var claudePath = ""
    /// `--permission-mode` for new sessions, or nil for the server's own setting.
    var permissionMode: String?
    /// The last session Claude Code reported, to continue it later.
    var lastSessionId: String?
    /// The Claude Code process Parley left running on the server, to reattach to it.
    var runId: String?

    var displayName: String { name.isEmpty ? hostname : name }

    /// Every address to try, the preferred one first.
    var addresses: [String] {
        var seen = Set<String>()
        return ([hostname] + (otherAddresses ?? []))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    /// The key under which the host key found at an address is remembered.
    func endpoint(_ address: String) -> String {
        port == 22 ? address.lowercased() : "[\(address.lowercased())]:\(port)"
    }

    var endpoints: [String] { addresses.map(endpoint) }

    var isComplete: Bool {
        !hostname.trimmingCharacters(in: .whitespaces).isEmpty && !username.trimmingCharacters(in: .whitespaces).isEmpty
            && (1...65535).contains(port)
    }
}

/// The permission modes Parley offers. `bypassPermissions` is left out on purpose.
enum PermissionMode: String, CaseIterable, Identifiable {
    case manual
    case acceptEdits
    case auto
    case plan

    var id: String { rawValue }

    var title: String {
        switch self {
        case .manual: "Ask Before Acting"
        case .acceptEdits: "Accept Edits"
        case .auto: "Auto"
        case .plan: "Plan Only"
        }
    }
}
