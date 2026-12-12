import NIOCore
import NIOPosix

/// Finds which of a server's addresses answers from here, such as its address at home or the
/// one it has on a VPN.
enum AddressRace {
    /// How long each address gets before the next one is tried alongside it.
    static let headStart: Duration = .milliseconds(400)

    /// Opens a TCP connection to the first address to answer, favouring those listed first.
    /// Nothing is read from it until the caller turns `autoRead` on.
    static func connect(_ hosts: [String], port: Int) async throws -> (host: String, channel: Channel) {
        let (results, continuation) = AsyncStream<(String, Result<Channel, Error>)>.makeStream()
        let attempts = hosts.enumerated().map { index, host in
            Task {
                do {
                    try await Task.sleep(for: headStart * index)
                    let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                        .connectTimeout(.seconds(15))
                        .channelOption(ChannelOptions.socketOption(.tcp_nodelay), value: 1)
                        .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
                        .channelOption(ChannelOptions.autoRead, value: false)
                        .connect(host: host, port: port).get()
                    if case .terminated = continuation.yield((host, .success(channel))) {
                        // Another address won while this one was connecting.
                        channel.close(promise: nil)
                    }
                } catch {
                    continuation.yield((host, .failure(error)))
                }
            }
        }

        var winner: (host: String, channel: Channel)?
        var failure: Error = SSHError.connectionClosed
        var failures = 0
        if !hosts.isEmpty {
            for await (host, result) in results {
                switch result {
                case .success(let channel):
                    winner = (host, channel)
                case .failure(let error):
                    if failures == 0 { failure = error }
                    failures += 1
                }
                if winner != nil || failures == hosts.count { break }
            }
        }
        continuation.finish()
        attempts.forEach { $0.cancel() }
        // Any that connected in the same moment as the winner.
        for await (_, result) in results {
            if case .success(let channel) = result { channel.close(promise: nil) }
        }
        try Task.checkCancellation()
        guard let winner else { throw failure }
        return winner
    }
}
