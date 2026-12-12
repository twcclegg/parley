import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import ParleySSH
import Testing

/// Two servers can share a port here, one on each loopback address, standing in for a server's
/// two addresses.
@Suite(.serialized) struct AddressTests {
    private let signIn = [SSHAuthentication.privateKey(NIOSSHPrivateKey(ed25519Key: .init()))]

    @Test func passesOverAnAddressThatDoesNotAnswer() async throws {
        let server = try await TestServer.start(on: "127.0.0.1")
        let started = ContinuousClock.now
        // 192.0.2.0/24 is set aside for documentation: nothing is there.
        let connection = try await connect(["192.0.2.1", "127.0.0.1"], to: server)
        #expect(connection.host == "127.0.0.1")
        #expect(ContinuousClock.now - started < .seconds(5))
        await connection.close()
        try await server.stop()
    }

    @Test func prefersTheFirstAddress() async throws {
        let first = try await TestServer.start(on: "::1")
        let second = try await TestServer.start(on: "127.0.0.1", port: first.port, key: first.key)
        let connection = try await connect(["::1", "127.0.0.1"], to: first)
        #expect(connection.host == "::1")
        await connection.close()
        try await first.stop()
        try await second.stop()
    }

    @Test func passesOverAnotherMachineWithoutSigningIn() async throws {
        let server = try await TestServer.start(on: "::1")
        let stranger = try await TestServer.start(on: "127.0.0.1", port: server.port)
        let connection = try await connect(["127.0.0.1", "::1"], to: server)
        #expect(connection.host == "::1")
        #expect(stranger.signIns.count == 0)
        #expect(server.signIns.count == 1)
        await connection.close()
        try await server.stop()
        try await stranger.stop()
    }

    @Test func saysWhenOnlyAnotherMachineAnswers() async throws {
        let server = try await TestServer.start(on: "::1")
        let stranger = try await TestServer.start(on: "127.0.0.1", port: server.port)
        try await server.stop()
        await #expect(throws: SSHError.wrongServer) { try await connect(["127.0.0.1", "::1"], to: server) }
        #expect(stranger.signIns.count == 0)
        try await stranger.stop()
    }

    @Test func passesOverAnAddressThatSaysNothing() async throws {
        let server = try await TestServer.start(on: "::1")
        let silent = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .bind(host: "127.0.0.1", port: server.port).get()
        let connection = try await connect(["127.0.0.1", "::1"], to: server)
        #expect(connection.host == "::1")
        await connection.close()
        try await server.stop()
        try await silent.close()
    }

    @Test func stopsWhenThePersonDeclines() async throws {
        let first = try await TestServer.start(on: "::1")
        let second = try await TestServer.start(on: "127.0.0.1", port: first.port, key: first.key)
        let asked = Counter()
        await #expect(throws: SSHError.hostKeyRejected) {
            try await SSHConnection.connect(
                hosts: ["::1", "127.0.0.1"], port: first.port, username: "test", authentication: signIn
            ) { _, _ in
                asked.add()
                return .declined
            }
        }
        #expect(asked.count == 1)
        try await first.stop()
        try await second.stop()
    }

    private func connect(_ hosts: [String], to server: TestServer) async throws -> SSHConnection {
        let expected = String(openSSHPublicKey: server.key.publicKey)
        return try await SSHConnection.connect(
            hosts: hosts, port: server.port, username: "test", authentication: signIn, handshakeTimeout: .seconds(1)
        ) { _, line in line == expected ? .trusted : .wrongServer }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}

/// An SSH server that lets anyone with a key in, and counts them.
private struct TestServer {
    let channel: Channel
    let key: NIOSSHPrivateKey
    let signIns: Counter
    let port: Int

    static func start(
        on host: String, port: Int = 0, key: NIOSSHPrivateKey = NIOSSHPrivateKey(ed25519Key: .init())
    ) async throws -> TestServer {
        let signIns = Counter()
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        NIOSSHHandler(
                            role: .server(.init(hostKeys: [key], userAuthDelegate: LetIn(signIns: signIns))),
                            allocator: channel.allocator,
                            inboundChildChannelInitializer: nil))
                }
            }
            .bind(host: host, port: port).get()
        return TestServer(channel: channel, key: key, signIns: signIns, port: try #require(channel.localAddress?.port))
    }

    func stop() async throws { try await channel.close() }

    private final class LetIn: NIOSSHServerUserAuthenticationDelegate, Sendable {
        let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .publicKey
        let signIns: Counter
        init(signIns: Counter) { self.signIns = signIns }

        func requestReceived(
            request: NIOSSHUserAuthenticationRequest, responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            signIns.add()
            responsePromise.succeed(.success)
        }
    }
}
