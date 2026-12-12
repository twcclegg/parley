import Foundation
import UIKit
import Observation
import ParleyCore
import ParleySSH

/// The conversation with the server's Claude Code agent: the SSH connection, the agent in its
/// tmux session, and the transcript built from what Claude Code saves.
@MainActor @Observable
final class ChatSession {
    enum Phase: Equatable {
        /// Not connected yet.
        case idle
        case connecting
        case connected
        /// The connection ended, or there's no agent. The transcript stays.
        case ended(String?)
    }

    private(set) var host: Host
    private(set) var phase: Phase = .idle
    private(set) var transcript = Transcript()
    /// What the agent's screen shows that the transcript doesn't, such as a menu to answer.
    private(set) var screen = AgentScreen()
    var draft = ""
    /// Images to send with the next message.
    var attachments: [ImageAttachment] = []
    /// Files to send with the next message.
    var files: [FileAttachment] = []
    /// How far the files being sent have got, from 0 to 1, while they upload.
    private(set) var uploadProgress: Double?

    private let store: HostStore
    private let keys: DeviceKeyStore
    private let prompter: HostKeyPrompter
    /// A terminal on the same server, for running commands yourself.
    @ObservationIgnored private(set) lazy var shell = ShellSession(
        host: { [unowned self] in self.host }, keys: keys, prompter: prompter)
    /// A terminal showing the agent's own screen, as at the machine.
    @ObservationIgnored private(set) lazy var agentTerminal = ShellSession(
        host: { [unowned self] in self.host }, keys: keys, prompter: prompter, command: agent.attachCommand)
    let agent: TmuxAgent
    /// The background agent this conversation is with, or nil for the machine's own agent.
    let background: ClaudeAgentInfo?
    /// The machine's background agents, as last listed. Only the machine's own agent's
    /// conversation keeps this up to date.
    private(set) var backgroundAgents: [ClaudeAgentInfo] = []
    private var connection: SSHConnection?
    /// Follows the transcript file on the server.
    private var output: SSHExecChannel?
    /// The transcript file being followed, and how many bytes of it have been read.
    private var transcriptPath: String?
    private var consumed = 0
    private var lines = LineSplitter()
    /// Bumped whenever connections are replaced, so work for an old one stops.
    private var generation = 0

    /// Reading a long conversation from the start would take a while; this much of its end is
    /// plenty to show.
    private static let initialBytes = 1_500_000

    init(host: Host, background: ClaudeAgentInfo? = nil, store: HostStore, keys: DeviceKeyStore, prompter: HostKeyPrompter) {
        self.host = host
        self.background = background
        self.agent = background.flatMap(TmuxAgent.background) ?? TmuxAgent()
        self.store = store
        self.keys = keys
        self.prompter = prompter
    }

    var canSend: Bool {
        phase == .connected && uploadProgress == nil
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || !files.isEmpty)
    }

    func addImages(_ images: [UIImage]) {
        for image in images {
            if let attachment = ImagePreparation.attachment(from: image) {
                attachments.append(attachment)
            } else {
                transcript.notice("That image is too large to send.", isError: true)
            }
        }
    }

    /// Adds files to send, copying each into the app first: a file from another app may only
    /// be readable for a moment.
    func addFiles(_ urls: [URL]) {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let copy = try Self.uploadsFolder().appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
                let destination = copy.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.copyItem(at: url, to: destination)
                let size = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                files.append(FileAttachment(name: url.lastPathComponent, size: size, url: destination))
            } catch {
                transcript.notice("Couldn't add \(url.lastPathComponent): \(error.localizedDescription)", isError: true)
            }
        }
    }

    func notice(_ text: String) {
        transcript.notice(text, isError: true)
    }

    func removeFile(_ file: FileAttachment) {
        files.removeAll { $0.id == file.id }
        try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
    }

    private static func uploadsFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Uploads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func addImageData(_ data: Data) {
        if let attachment = ImagePreparation.attachment(from: data) {
            attachments.append(attachment)
        } else {
            transcript.notice("That image couldn't be read or is too large to send.", isError: true)
        }
    }

    var title: String { background?.displayName ?? host.displayName }
    var directory: String { background.map { ($0.cwd as NSString).abbreviatingWithTildeInPath } ?? host.directory }
    /// The folder and, for a server with several addresses, the one in use.
    var subtitle: String {
        guard phase == .connected, host.addresses.count > 1, let connection else { return directory }
        return "\(directory) · \(connection.host)"
    }

    /// Background agents waiting for you.
    var waitingAgents: Int { backgroundAgents.filter(\.isWaitingForYou).count }

    /// Lists the machine's Claude Code sessions.
    func refreshAgents() async {
        guard background == nil, let connection,
            let output = try? await connection.run(ClaudeAgentInfo.listCommand).stdout
        else { return }
        let agents = ClaudeAgentInfo.parse(output).filter(\.isBackground)
        if agents != backgroundAgents { backgroundAgents = agents }
    }

    /// Whether Claude is waiting for an answer on its screen.
    var hasPendingQuestion: Bool { screen.menu != nil }

    /// Whether Claude is working on something.
    var isWorking: Bool { transcript.isBusy || screen.isWorking }

    // MARK: - Connecting

    /// Connects to the server's agent and follows its conversation.
    func start() async {
        if let current = store.host(host.id) { host = current }
        closeConnection()
        generation += 1
        let generation = self.generation
        phase = .connecting

        do {
            let key = try keys.deviceKey()
            let host = self.host
            let prompter = self.prompter
            let connection = try await SSHConnection.connect(to: host, authentication: [.privateKey(key.privateKey)], prompter: prompter)
            guard generation == self.generation else {
                await connection.close()
                return
            }
            self.connection = connection
            switch TmuxAgent.parseLocation(try await connection.run(agent.locateCommand).stdout) {
            case .noSession:
                if let background { throw AgentGone(name: background.displayName) }
                throw NoAgent(host: host.displayName, session: agent.session)
            case .none:
                break
            case .file(let path, let size):
                try await follow(path: path, size: size, connection: connection, generation: generation)
            }
            guard generation == self.generation else { return }
            phase = .connected
            Task { await self.watchScreen(generation: generation) }
        } catch {
            guard generation == self.generation else { return }
            closeConnection()
            let reason = prompter.mismatch(for: host, after: error) ?? Self.describe(error)
            phase = .ended(reason)
            transcript.notice(reason, isError: true)
        }
    }

    /// Follows a transcript file: from where Parley left off if it's the one already shown,
    /// else from near its end.
    private func follow(path: String, size: Int, connection: SSHConnection, generation: Int) async throws {
        if path != transcriptPath || consumed > size {
            transcript = Transcript()
            transcriptPath = path
            consumed = max(0, size - Self.initialBytes)
            // Starting mid-line, the first line is a fragment that won't parse, and is skipped.
            lines.reset()
        }
        let output = try await connection.exec(agent.followCommand(path: path, from: consumed))
        guard generation == self.generation else {
            await output.close()
            return
        }
        self.output = output
        Task { await self.read(output, generation: generation) }
    }

    /// Leaves the agent running and closes the connection.
    func disconnect() async {
        if let close = agent.closeCommand, let connection {
            _ = try? await connection.run(close)
        }
        closeConnection()
        phase = .ended(nil)
    }

    /// After the app comes back from the background, or the network changes: reconnect if the connection dropped.
    func resumeIfDropped() async {
        // An upload can hold up the check that the connection answers.
        guard uploadProgress == nil else { return }
        switch phase {
        case .ended(let reason) where reason != nil:
            await start()
        case .connected:
            _ = await ensureConnected()
        default:
            break
        }
    }

    /// Checks that the connection still answers, and reconnects if it doesn't. A connection can
    /// die without notice while the phone sleeps; writes to it then go nowhere and never fail.
    private func ensureConnected() async -> Bool {
        guard phase == .connected, let connection else { return false }
        if await connection.ping() { return true }
        // Something else may have replaced the connection while the ping waited.
        guard connection === self.connection else { return phase == .connected }
        await start()
        return phase == .connected
    }

    private func closeConnection() {
        generation += 1
        let output = self.output, connection = self.connection
        self.output = nil
        self.connection = nil
        Task {
            await output?.close()
            await connection?.close()
        }
    }

    struct AgentGone: LocalizedError {
        let name: String
        var errorDescription: String? { "Couldn't open the background agent \(name). It may have finished or been stopped." }
    }

    struct NoAgent: LocalizedError {
        let host: String
        let session: String
        var errorDescription: String? {
            "There's no Claude agent running on \(host). Parley looks for Claude Code in the tmux session '\(session)', which the server's agent service keeps running."
        }
    }

    // MARK: - Talking

    func sendDraft() async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let images = attachments, files = self.files
        guard !text.isEmpty || !images.isEmpty || !files.isEmpty, phase == .connected, uploadProgress == nil else { return }
        draft = ""
        attachments = []
        self.files = []
        do {
            try await submit(text, images: images, files: files)
            for file in files { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
        } catch {
            draft = text
            attachments = images
            self.files = files
        }
    }

    /// Types a message into Claude Code, as if at the machine. Pictures go to the server first,
    /// and their paths go in the message for Claude to open. If it can't be sent, the
    /// transcript says so and this throws.
    func submit(_ text: String, images: [ImageAttachment] = [], files: [FileAttachment] = []) async throws {
        defer { uploadProgress = nil }
        do {
            guard await ensureConnected(), let connection else { throw SSHError.connectionClosed }
            var message = text
            var paths: [String] = []
            let total = max(1, files.reduce(0) { $0 + $1.size })
            var done = 0
            if !files.isEmpty { uploadProgress = 0 }
            for file in files {
                let before = done
                let saved = try await connection.run(
                    TmuxAgent.uploadCommand(name: file.name, folder: String(file.id.uuidString.prefix(8)).lowercased()),
                    inputFile: file.url
                ) { [weak self] sent in
                    Task { @MainActor in self?.uploadProgress = Double(before + sent) / Double(total) }
                }
                done += file.size
                let path = saved.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                guard saved.status == 0, !path.isEmpty else { throw SendError(detail: saved.stderr) }
                paths.append(path)
            }
            if !paths.isEmpty {
                message += (message.isEmpty ? "" : "\n\n") + paths.joined(separator: "\n")
            }
            for image in images {
                let ext = image.mediaType == "image/png" ? "png" : "jpg"
                let saved = try await connection.run(TmuxAgent.uploadCommand(name: "\(image.id.uuidString.lowercased()).\(ext)"), input: image.data)
                let path = saved.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                guard saved.status == 0, !path.isEmpty else { throw SendError(detail: saved.stderr) }
                message += (message.isEmpty ? "" : "\n\n") + path
            }
            transcript.beginUserTurn(message, images: images)
            let typed = try await connection.run(agent.typeCommand, input: Data(message.utf8))
            guard typed.status == 0 else { throw SendError(detail: typed.stderr) }
        } catch {
            transcript.notice("Couldn't send: \(Self.describe(error))", isError: true)
            throw error
        }
    }

    struct SendError: LocalizedError {
        let detail: String
        var errorDescription: String? {
            let detail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "The server didn't take the message." : detail
        }
    }

    /// Stops what Claude is doing, as Esc does at the machine.
    func interrupt() async {
        await press(["Escape"])
    }

    /// Answers the menu on Claude's screen with one of its options.
    func choose(_ option: Int) async {
        guard let menu = screen.menu, menu.options.indices.contains(option) else { return }
        screen.menu = nil
        await press(menu.keys(choosing: option))
        await refreshScreen()
    }

    private func press(_ keys: [String]) async {
        guard await ensureConnected(), let connection else { return }
        _ = try? await connection.run(agent.keysCommand(keys))
    }

    // MARK: - Reading

    private func read(_ output: SSHExecChannel, generation: Int) async {
        for await chunk in output.stdout {
            guard generation == self.generation else { return }
            await apply(chunk, generation: generation)
        }
        guard generation == self.generation else { return }
        closeConnection()
        phase = .ended("The connection was lost. Claude carries on on the server.")
    }

    /// Reads complete lines of the transcript file.
    private func apply(_ chunk: Data, generation: Int) async {
        let complete = lines.append(chunk)
        guard !complete.isEmpty else { return }
        // Parsed off the main thread: a line with a picture in it can be megabytes.
        let messages = await Task.detached(priority: .userInitiated) {
            complete.map { JSON.parseLine($0).flatMap(SessionLog.message(from:)) }
        }.value
        guard generation == self.generation else { return }
        for (line, message) in zip(complete, messages) {
            consumed += line.count + 1
            if let message { _ = transcript.apply(message) }
        }
    }

    /// Keeps an eye on the agent's screen while connected: for menus to answer, and for a
    /// new transcript file, as after /clear.
    private func watchScreen(generation: Int) async {
        var ticks = 0
        while generation == self.generation, phase == .connected {
            await refreshScreen()
            if ticks % 20 == 0 { await refreshAgents() }
            ticks += 1
            if ticks % 10 == 0, let connection,
                case .file(let path, let size)? = try? TmuxAgent.parseLocation(await connection.run(agent.locateCommand).stdout),
                path != transcriptPath
            {
                output.map { channel in Task { await channel.close() } }
                try? await follow(path: path, size: size, connection: connection, generation: generation)
            }
            try? await Task.sleep(for: .seconds(1.5))
        }
    }

    private func refreshScreen() async {
        guard let connection, let text = try? await connection.run(agent.screenCommand).stdout else { return }
        let parsed = AgentScreen.parse(text)
        if parsed != screen { screen = parsed }
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        let text = String(describing: error)
        if text.contains("connectTimeout") || text.contains("timedOut") {
            return "The server didn't answer. Check the address and that you're on a network that reaches it."
        }
        if text.contains("NIOConnectionError") || text.contains("connectFailed") {
            return "Couldn't reach the server. Check the address and port."
        }
        return text
    }
}

/// Keeps one conversation per server alive while you move around the app.
@MainActor @Observable
final class SessionStore {
    private var sessions: [Host.ID: ChatSession] = [:]
    /// Conversations with background agents, by server and agent.
    private var agentSessions: [String: ChatSession] = [:]

    func session(for host: Host, agent: ClaudeAgentInfo, store: HostStore, keys: DeviceKeyStore, prompter: HostKeyPrompter) -> ChatSession {
        let key = "\(host.id.uuidString)/\(agent.id ?? agent.sessionId)"
        if let session = agentSessions[key] { return session }
        let session = ChatSession(host: host, background: agent, store: store, keys: keys, prompter: prompter)
        agentSessions[key] = session
        return session
    }

    func session(for host: Host, store: HostStore, keys: DeviceKeyStore, prompter: HostKeyPrompter) -> ChatSession {
        AppModel.shared.noteOpened(host)
        if let session = sessions[host.id] { return session }
        let session = ChatSession(host: host, store: store, keys: keys, prompter: prompter)
        sessions[host.id] = session
        return session
    }

    func existing(_ id: Host.ID) -> ChatSession? { sessions[id] }

    func remove(_ id: Host.ID) async {
        await sessions[id]?.disconnect()
        sessions[id]?.shell.close()
        sessions[id] = nil
        for (key, session) in agentSessions where key.hasPrefix(id.uuidString + "/") {
            await session.disconnect()
            session.shell.close()
            agentSessions[key] = nil
        }
    }

    func resumeDropped() async {
        for session in sessions.values { await session.resumeIfDropped() }
        for session in agentSessions.values { await session.resumeIfDropped() }
    }
}
