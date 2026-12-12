import Foundation
import Observation
import ParleyCore
import ParleySSH

/// Server host keys you've trusted, by endpoint, like `~/.ssh/known_hosts`.
@MainActor @Observable
final class KnownHosts {
    private(set) var keys: [String: String]
    private let defaultsKey = "knownHosts"

    init() {
        keys = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
    }

    func key(for endpoint: String) -> String? { keys[endpoint] }

    func trust(_ keyLine: String, for endpoint: String) {
        keys[endpoint] = keyLine
        UserDefaults.standard.set(keys, forKey: defaultsKey)
    }

    func forget(_ endpoint: String) {
        keys[endpoint] = nil
        UserDefaults.standard.set(keys, forKey: defaultsKey)
    }
}

/// Asks you whether to trust a server you haven't connected to before.
@MainActor @Observable
final class HostKeyPrompter {
    struct Prompt: Identifiable {
        let id = UUID()
        let hostLabel: String
        let keyType: String
        let fingerprint: String
        fileprivate let continuation: CheckedContinuation<Bool, Never>
    }

    var current: Prompt?
    let known: KnownHosts
    /// Why the last check said no, when it was a changed key rather than your choice.
    private(set) var mismatches: [String: String] = [:]

    init(known: KnownHosts) {
        self.known = known
    }

    func validate(_ keyLine: String, at address: String, of host: Host) async -> HostKeyVerdict {
        let endpoint = host.endpoint(address)
        let presented = OpenSSHKey.fingerprint(of: keyLine)
        if let saved = known.key(for: endpoint) {
            if Self.sameKey(saved, keyLine) { return .trusted }
            let savedPrint = OpenSSHKey.fingerprint(of: saved)?.fingerprint ?? "unknown"
            mismatches[endpoint] =
                "The host key at \(address) has changed. Saved: \(savedPrint). Now: \(presented?.fingerprint ?? "unknown"). "
                + (host.addresses.count > 1
                    ? "You may be on a network where that address is another machine, and the server's other addresses didn't work. "
                    : "")
                + "Only if you expected the server's key to change, forget the saved key in the server's settings and connect again."
            return .wrongServer
        }
        // A new address for a server whose key is already trusted has to present that key.
        let trusted = host.endpoints.compactMap { known.key(for: $0) }
        if !trusted.isEmpty {
            if trusted.contains(where: { Self.sameKey($0, keyLine) }) {
                known.trust(keyLine, for: endpoint)
                return .trusted
            }
            mismatches[endpoint] =
                "The machine at \(address) has a different host key (\(presented?.fingerprint ?? "unknown")) from this server's other addresses, so Parley didn't sign in to it. Check the address in the server's settings."
            return .wrongServer
        }
        // Only one question at a time.
        while current != nil { try? await Task.sleep(for: .milliseconds(200)) }
        let accepted = await withCheckedContinuation { continuation in
            current = Prompt(
                hostLabel: host.port == 22 ? address : "\(address):\(host.port)",
                keyType: presented?.type ?? "unknown",
                fingerprint: presented?.fingerprint ?? "unknown",
                continuation: continuation
            )
        }
        if accepted { known.trust(keyLine, for: endpoint) }
        return accepted ? .trusted : .declined
    }

    func answer(_ trust: Bool) {
        guard let prompt = current else { return }
        current = nil
        prompt.continuation.resume(returning: trust)
    }

    /// What to say about a connection that failed over the host key, or nil if it failed over
    /// something else: an address with the wrong key may have been passed over for a good one.
    func mismatch(for host: Host, after error: Error) -> String? {
        guard case SSHError.wrongServer = error else { return nil }
        return host.endpoints.lazy.compactMap { self.mismatches[$0] }.first
    }

    func clearMismatches(for host: Host) {
        for endpoint in host.endpoints { mismatches[endpoint] = nil }
    }

    private static func sameKey(_ a: String, _ b: String) -> Bool {
        let fieldsA = a.split(separator: " "), fieldsB = b.split(separator: " ")
        return fieldsA.count >= 2 && fieldsB.count >= 2 && fieldsA[0] == fieldsB[0] && fieldsA[1] == fieldsB[1]
    }
}
