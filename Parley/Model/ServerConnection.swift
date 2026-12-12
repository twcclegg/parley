import ParleySSH

extension SSHConnection {
    /// Connects to a server at whichever of its addresses answers from here.
    @MainActor
    static func connect(
        to host: Host, authentication: [SSHAuthentication], prompter: HostKeyPrompter
    ) async throws -> SSHConnection {
        prompter.clearMismatches(for: host)
        return try await connect(
            hosts: host.addresses,
            port: host.port,
            username: host.username,
            authentication: authentication,
            validateHostKey: { address, line in await prompter.validate(line, at: address, of: host) }
        )
    }
}
