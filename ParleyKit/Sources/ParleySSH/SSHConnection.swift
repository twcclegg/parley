import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOFoundationCompat
import NIOPosix
import NIOSSH

/// How to sign in, tried in order.
public enum SSHAuthentication: Sendable {
    case privateKey(NIOSSHPrivateKey)
    case password(String)
}

public enum SSHError: Error, LocalizedError, Sendable {
    case hostKeyRejected
    case wrongServer
    case authenticationFailed
    case connectionClosed
    case commandRefused

    public var errorDescription: String? {
        switch self {
        case .hostKeyRejected:
            return "The server's host key wasn't trusted, so Parley didn't sign in."
        case .wrongServer:
            return "The machine at that address isn't this server: its host key is different."
        case .authenticationFailed:
            return "The server didn't accept this device's key. Install the key on the server, then try again."
        case .connectionClosed:
            return "The connection closed."
        case .commandRefused:
            return "The server refused to run the command."
        }
    }
}

/// What to make of the host key a server presented.
public enum HostKeyVerdict: Sendable {
    case trusted
    /// It isn't this server's key: that address leads to some other machine from here.
    case wrongServer
    /// The person was asked and said no.
    case declined
}

/// One SSH connection to a server.
public final class SSHConnection: @unchecked Sendable {
    private let channel: Channel
    /// Which of the server's addresses this connection goes to.
    public let host: String

    private init(channel: Channel, host: String) {
        self.channel = channel
        self.host = host
    }

    /// Connects to whichever of a server's addresses answers, and signs in. `validateHostKey`
    /// decides whether to trust the host key found at an address; it gets the address and the
    /// key as an OpenSSH public key line.
    ///
    /// A private address can belong to some other machine on another network. One that presents
    /// the wrong key, or doesn't speak SSH, is passed over for the next, before signing in.
    public static func connect(
        hosts: [String],
        port: Int,
        username: String,
        authentication: [SSHAuthentication],
        handshakeTimeout: TimeAmount = .seconds(10),
        validateHostKey: @escaping @Sendable (_ host: String, _ keyLine: String) async -> HostKeyVerdict
    ) async throws -> SSHConnection {
        var remaining = hosts
        var failure: Error?
        while true {
            let host: String, channel: Channel
            do {
                (host, channel) = try await AddressRace.connect(remaining, port: port)
            } catch {
                // Why an address that answered was no good says more than that others didn't.
                throw failure ?? error
            }
            do {
                try await signIn(
                    on: channel, username: username, authentication: authentication, handshakeTimeout: handshakeTimeout
                ) { line in await validateHostKey(host, line) }
                return SSHConnection(channel: channel, host: host)
            } catch {
                channel.close(promise: nil)
                switch error {
                case SSHError.authenticationFailed, SSHError.hostKeyRejected: throw error
                default: break
                }
                if failure == nil { failure = error }
                remaining.removeAll { $0 == host }
                if remaining.isEmpty { throw failure ?? error }
            }
        }
    }

    private static func signIn(
        on channel: Channel,
        username: String,
        authentication: [SSHAuthentication],
        handshakeTimeout: TimeAmount,
        validateHostKey: @escaping @Sendable (String) async -> HostKeyVerdict
    ) async throws {
        let authenticated = OnceResult(channel.eventLoop.makePromise(of: Void.self))
        // Only until the host key arrives: after that, a person may be deciding about it.
        let timer = channel.eventLoop.scheduleTask(in: handshakeTimeout) { authenticated.fail(SSHError.connectionClosed) }
        defer { timer.cancel() }
        // swift-nio-ssh doesn't report running out of methods; it just stops. Fail here instead.
        let userAuth = UserAuthenticationDelegate(username: username, methods: authentication) {
            authenticated.fail(SSHError.authenticationFailed)
        }
        let serverAuth = HostKeyDelegate { line in
            timer.cancel()
            return await validateHostKey(line)
        }
        do {
            try await channel.eventLoop.submit {
                let ssh = NIOSSHHandler(
                    role: .client(.init(userAuthDelegate: userAuth, serverAuthDelegate: serverAuth)),
                    allocator: channel.allocator,
                    inboundChildChannelInitializer: nil
                )
                try channel.pipeline.syncOperations.addHandlers([
                    ssh,
                    AuthenticationWatcher(promise: authenticated, hostKeyDelegate: serverAuth),
                ])
            }.get()
            try await channel.setOption(ChannelOptions.autoRead, value: true).get()
        } catch {
            authenticated.fail(error)
        }
        try await authenticated.future.get()
    }

    /// Runs a command, with its stdin, stdout and stderr open as streams.
    public func exec(_ command: String) async throws -> SSHExecChannel {
        try await open(.exec(command))
    }

    /// Starts the user's login shell on a pseudo-terminal, as `ssh` does with no command. With a
    /// terminal, `sudo` and other password prompts work, and what's typed goes only to the server.
    public func shell(terminal: SSHTerminal) async throws -> SSHExecChannel {
        try await open(.shell(terminal))
    }

    /// Runs a command on a pseudo-terminal, as `ssh -t host command` does.
    public func exec(_ command: String, terminal: SSHTerminal) async throws -> SSHExecChannel {
        try await open(.terminalCommand(command, terminal))
    }

    private func open(_ request: ExecHandler.Request) async throws -> SSHExecChannel {
        let (stdout, stdoutContinuation) = AsyncStream<Data>.makeStream()
        let (stderr, stderrContinuation) = AsyncStream<Data>.makeStream()
        let exitStatus = channel.eventLoop.makePromise(of: Int?.self)
        let childPromise = channel.eventLoop.makePromise(of: Channel.self)
        let parent = channel

        parent.eventLoop.execute {
            do {
                let ssh = try parent.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(childPromise, channelType: .session) { child, type in
                    guard type == .session else {
                        return child.eventLoop.makeFailedFuture(SSHError.commandRefused)
                    }
                    return child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(
                            ExecHandler(
                                request: request,
                                stdout: stdoutContinuation,
                                stderr: stderrContinuation,
                                exitStatus: exitStatus
                            )
                        )
                    }
                }
            } catch {
                childPromise.fail(error)
            }
        }

        do {
            let child = try await childPromise.futureResult.get()
            return SSHExecChannel(channel: child, stdout: stdout, stderr: stderr, exitStatus: exitStatus.futureResult)
        } catch {
            stdoutContinuation.finish()
            stderrContinuation.finish()
            exitStatus.succeed(nil)
            throw error
        }
    }

    /// Runs a command to completion and returns its exit status and output.
    public func run(_ command: String) async throws -> (status: Int?, stdout: String, stderr: String) {
        let exec = try await exec(command)
        await exec.closeInput()
        async let out = Self.collect(exec.stdout)
        async let err = Self.collect(exec.stderr)
        let (stdout, stderr) = await (out, err)
        return (await exec.exitStatus, stdout, stderr)
    }

    /// Runs a command with `input` on its stdin, to completion.
    public func run(_ command: String, input: Data) async throws -> (status: Int?, stdout: String, stderr: String) {
        let exec = try await exec(command)
        try await exec.write(input)
        await exec.closeInput()
        async let out = Self.collect(exec.stdout)
        async let err = Self.collect(exec.stderr)
        let (stdout, stderr) = await (out, err)
        return (await exec.exitStatus, stdout, stderr)
    }

    /// Runs a command with a file on its stdin, sent a piece at a time so a large file needn't
    /// be in memory at once. `progress` hears how many bytes have gone.
    public func run(
        _ command: String, inputFile: URL, progress: (@Sendable (Int) -> Void)? = nil
    ) async throws -> (status: Int?, stdout: String, stderr: String) {
        let handle = try FileHandle(forReadingFrom: inputFile)
        defer { try? handle.close() }
        let exec = try await exec(command)
        async let out = Self.collect(exec.stdout)
        async let err = Self.collect(exec.stderr)
        var sent = 0
        do {
            while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try Task.checkCancellation()
                try await exec.write(chunk)
                sent += chunk.count
                progress?(sent)
            }
        } catch {
            await exec.close()
            _ = await (out, err)
            throw error
        }
        await exec.closeInput()
        let (stdout, stderr) = await (out, err)
        return (await exec.exitStatus, stdout, stderr)
    }

    private static func collect(_ stream: AsyncStream<Data>) async -> String {
        var data = Data()
        for await chunk in stream { data.append(chunk) }
        return String(decoding: data, as: UTF8.self)
    }

    public var isActive: Bool { channel.isActive }

    /// Whether the server still answers, checked by running `true`. A connection can die without
    /// either end noticing, for example while the phone sleeps; this finds out within `timeout`.
    public func ping(timeout: TimeAmount = .seconds(5)) async -> Bool {
        guard channel.isActive else { return false }
        let answered = OnceResult(channel.eventLoop.makePromise(of: Void.self))
        let timer = channel.eventLoop.scheduleTask(in: timeout) { answered.fail(SSHError.connectionClosed) }
        defer { timer.cancel() }
        Task {
            do {
                let result = try await self.run("true")
                if result.status == 0 { answered.succeed() } else { answered.fail(SSHError.commandRefused) }
            } catch {
                answered.fail(error)
            }
        }
        do {
            try await answered.future.get()
            return true
        } catch {
            return false
        }
    }

    public func close() async {
        try? await channel.close()
    }
}

/// A command running on the server.
public final class SSHExecChannel: @unchecked Sendable {
    private let channel: Channel
    public let stdout: AsyncStream<Data>
    public let stderr: AsyncStream<Data>
    private let exitFuture: EventLoopFuture<Int?>

    init(channel: Channel, stdout: AsyncStream<Data>, stderr: AsyncStream<Data>, exitStatus: EventLoopFuture<Int?>) {
        self.channel = channel
        self.stdout = stdout
        self.stderr = stderr
        self.exitFuture = exitStatus
    }

    /// Writes to the command's stdin.
    public func write(_ data: Data) async throws {
        let buffer = ByteBuffer(data: data)
        try await channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer))).get()
    }

    /// Sends end-of-file on stdin.
    public func closeInput() async {
        try? await channel.close(mode: .output).get()
    }

    public func close() async {
        try? await channel.close().get()
    }

    /// Tells the server the terminal's new size, for a shell started with `shell(terminal:)`.
    public func resize(columns: Int, rows: Int) {
        let request = SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: columns, terminalRowHeight: rows, terminalPixelWidth: 0, terminalPixelHeight: 0)
        channel.triggerUserOutboundEvent(request, promise: nil)
    }

    /// The command's exit status once it has ended; nil if the server didn't say.
    public var exitStatus: Int? {
        get async { (try? await exitFuture.get()) ?? nil }
    }
}

// MARK: - Handlers

/// A promise that may be completed from several places; only the first completion counts.
private final class OnceResult: Sendable {
    private let promise: NIOLockedValueBox<EventLoopPromise<Void>?>
    let future: EventLoopFuture<Void>

    init(_ promise: EventLoopPromise<Void>) {
        self.promise = NIOLockedValueBox(promise)
        self.future = promise.futureResult
    }

    func succeed() { take()?.succeed(()) }
    func fail(_ error: Error) { take()?.fail(error) }

    private func take() -> EventLoopPromise<Void>? {
        promise.withLockedValue { value in
            defer { value = nil }
            return value
        }
    }
}

private final class UserAuthenticationDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private var remaining: [SSHAuthentication]
    private let exhausted: @Sendable () -> Void

    init(username: String, methods: [SSHAuthentication], exhausted: @escaping @Sendable () -> Void) {
        self.username = username
        self.remaining = methods
        self.exhausted = exhausted
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        while !remaining.isEmpty {
            switch remaining.removeFirst() {
            case .privateKey(let key) where availableMethods.contains(.publicKey):
                nextChallengePromise.succeed(
                    NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: .privateKey(.init(privateKey: key)))
                )
                return
            case .password(let password) where availableMethods.contains(.password):
                nextChallengePromise.succeed(
                    NIOSSHUserAuthenticationOffer(username: username, serviceName: "", offer: .password(.init(password: password)))
                )
                return
            default:
                continue
            }
        }
        nextChallengePromise.succeed(nil)
        exhausted()
    }
}

private final class HostKeyDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let validate: @Sendable (String) async -> HostKeyVerdict
    private let rejected = NIOLockedValueBox<SSHError?>(nil)
    /// Set when the host key check said no, so the failure can be reported as that.
    var rejection: SSHError? { rejected.withLockedValue { $0 } }

    init(validate: @escaping @Sendable (String) async -> HostKeyVerdict) {
        self.validate = validate
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let line = String(openSSHPublicKey: hostKey)
        let validate = self.validate
        Task {
            let rejection: SSHError
            switch await validate(line) {
            case .trusted:
                validationCompletePromise.succeed(())
                return
            case .wrongServer: rejection = .wrongServer
            case .declined: rejection = .hostKeyRejected
            }
            self.rejected.withLockedValue { $0 = rejection }
            validationCompletePromise.fail(rejection)
        }
    }
}

/// Completes the connect call once the server accepts us, or fails it with why it didn't.
private final class AuthenticationWatcher: ChannelInboundHandler {
    typealias InboundIn = Any

    private let promise: OnceResult
    private let hostKeyDelegate: HostKeyDelegate

    init(promise: OnceResult, hostKeyDelegate: HostKeyDelegate) {
        self.promise = promise
        self.hostKeyDelegate = hostKeyDelegate
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            promise.succeed()
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(SSHError.connectionClosed)
        context.fireChannelInactive()
    }

    private func fail(_ error: Error) {
        promise.fail(hostKeyDelegate.rejection ?? error)
    }
}

/// The size and type of a pseudo-terminal.
public struct SSHTerminal: Sendable {
    public var type: String
    public var columns: Int
    public var rows: Int

    public init(type: String = "xterm-256color", columns: Int, rows: Int) {
        self.type = type
        self.columns = columns
        self.rows = rows
    }
}

private final class ExecHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    enum Request {
        case exec(String)
        case shell(SSHTerminal)
        case terminalCommand(String, SSHTerminal)
    }

    private let request: Request
    private let stdout: AsyncStream<Data>.Continuation
    private let stderr: AsyncStream<Data>.Continuation
    private let exitStatus: EventLoopPromise<Int?>
    private var status: Int?

    init(
        request: Request,
        stdout: AsyncStream<Data>.Continuation,
        stderr: AsyncStream<Data>.Continuation,
        exitStatus: EventLoopPromise<Int?>
    ) {
        self.request = request
        self.stdout = stdout
        self.stderr = stderr
        self.exitStatus = exitStatus
    }

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
    }

    func channelActive(context: ChannelHandlerContext) {
        switch request {
        case .exec(let command):
            let exec = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
            context.triggerUserOutboundEvent(exec, promise: nil)
        case .shell(let terminal):
            context.triggerUserOutboundEvent(Self.pseudoTerminal(terminal), promise: nil)
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: true), promise: nil)
        case .terminalCommand(let command, let terminal):
            context.triggerUserOutboundEvent(Self.pseudoTerminal(terminal), promise: nil)
            let exec = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
            context.triggerUserOutboundEvent(exec, promise: nil)
        }
        context.fireChannelActive()
    }

    private static func pseudoTerminal(_ terminal: SSHTerminal) -> SSHChannelRequestEvent.PseudoTerminalRequest {
        SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: terminal.type,
            terminalCharacterWidth: terminal.columns,
            terminalRowHeight: terminal.rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])
        )
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(var buffer) = message.data,
            let bytes = buffer.readData(length: buffer.readableBytes)
        else { return }
        switch message.type {
        case .channel: stdout.yield(bytes)
        case .stdErr: stderr.yield(bytes)
        default: break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let exit as SSHChannelRequestEvent.ExitStatus:
            status = exit.exitStatus
        case is ChannelFailureEvent:
            stderr.yield(Data("The server refused to run the command.\n".utf8))
            context.close(promise: nil)
        case ChannelEvent.inputClosed:
            stdout.finish()
        default:
            break
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        stdout.finish()
        stderr.finish()
        exitStatus.succeed(status)
        context.fireChannelInactive()
    }
}
