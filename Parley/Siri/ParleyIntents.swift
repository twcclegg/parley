import AppIntents
import Foundation
import ParleyCore
import UserNotifications

/// A server added in Parley, where Claude Code runs.
@available(iOS 27.3, visionOS 27.3, *)
struct ServerEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: "Server", numericFormat: "\(placeholder: .int) servers")
    static let defaultQuery = ServerQuery()

    let id: UUID

    @Property(title: "Name", description: "The name the person gave this server in Parley.")
    var name: String

    @Property(title: "Folder", description: "The folder on the server that Claude Code works in.")
    var directory: String

    init(_ host: Host) {
        id = host.id
        name = host.displayName
        directory = host.directory
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(directory)")
    }
}

@available(iOS 27.3, visionOS 27.3, *)
struct ServerQuery: EnumerableEntityQuery {
    @MainActor func entities(for identifiers: [UUID]) async throws -> [ServerEntity] {
        identifiers.compactMap { AppModel.shared.hosts.host($0) }.map(ServerEntity.init)
    }

    @MainActor func allEntities() async throws -> [ServerEntity] {
        AppModel.shared.hosts.hosts.map(ServerEntity.init)
    }

    @MainActor func suggestedEntities() async throws -> [ServerEntity] {
        try await allEntities()
    }
}

enum SiriError: Error, CustomLocalizedStringResourceConvertible {
    case noServer
    case couldNotConnect(String?)
    case nothingYet
    case modelUnavailable(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .noServer: "There's no server in Parley yet. Add one in the app first."
        case .couldNotConnect(let reason?): "Parley couldn't reach the server. \(reason)"
        case .couldNotConnect(nil): "Parley couldn't reach the server."
        case .nothingYet: "Claude hasn't replied to anything yet."
        case .modelUnavailable(let reason): "\(reason)"
        }
    }
}

@available(iOS 27.3, visionOS 27.3, *)
@MainActor
private func host(for server: ServerEntity?) throws -> Host {
    let model = AppModel.shared
    if let server, let host = model.hosts.host(server.id) { return host }
    guard let host = model.defaultHost else { throw SiriError.noServer }
    return host
}

/// Claude's latest reply on a server, reattaching to Claude Code if Parley isn't connected.
@available(iOS 27.3, visionOS 27.3, *)
@MainActor
private func lastReply(on server: ServerEntity?) async throws -> String {
    let session = AppModel.shared.session(for: try host(for: server))
    if session.transcript.lastReply == nil { try await session.connectForSiri(starting: false) }
    guard let reply = session.transcript.lastReply else { throw SiriError.nothingYet }
    return reply
}

// MARK: - Sending

@available(iOS 27.3, visionOS 27.3, *)
@AppIntent(.tool)
struct SendToClaudeIntent: AppIntent, LongRunningIntent {
    static let title: LocalizedStringResource = "Send to Claude"
    static let description = IntentDescription(
        """
        Sends a message to Claude Code, the AI coding assistant running on one of the person's \
        servers, as if they typed it in Parley. Claude then works on it on the server, which \
        can take minutes. Parley shows its progress and sends a notification when Claude \
        finishes or needs an answer.
        """)
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: "Message",
        description: "What to tell or ask Claude, in the person's own words. Pass it on as they said it.")
    var message: String

    @Parameter(
        title: "Server",
        description: "The server whose Claude Code gets the message. Leave empty for the one the person used last.")
    var server: ServerEntity?

    static var parameterSummary: some ParameterSummary {
        Summary("Send \(\.$message) to Claude on \(\.$server)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let host = try host(for: server)
        let session = AppModel.shared.session(for: host)
        try await session.connectForSiri(starting: true)
        try await session.submit(message)
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])

        let progress = self.progress
        let outcome = try await performBackgroundTask { @MainActor @Sendable in
            progress.totalUnitCount = 100
            progress.localizedDescription = "Claude is working on \(host.displayName)"
            let start = ContinuousClock.now
            return try await session.waitForTurn(timeout: .seconds(30 * 60)) { activity in
                // Claude's turns have no known length: creep towards the end.
                let seconds = (ContinuousClock.now - start) / .seconds(1)
                progress.completedUnitCount = Int64(95 * (1 - exp(-seconds / 120)))
                progress.localizedAdditionalDescription = activity
            }
        }

        let dialog: IntentDialog
        switch outcome {
        case .finished:
            let reply = session.transcript.lastReply.map(SpokenText.from(markdown:)) ?? ""
            await notify(title: "Claude replied on \(host.displayName)", body: reply.isEmpty ? "Claude finished." : reply)
            dialog = "Claude finished on \(host.displayName). Ask me to read or summarise the reply."
        case .needsYou:
            await notify(title: "Claude needs you on \(host.displayName)", body: "Open Parley to allow a tool or answer Claude's question.")
            dialog = "Claude needs your answer on \(host.displayName). Open Parley to reply."
        case .ended(let reason):
            dialog = "Claude Code stopped on \(host.displayName). \(reason ?? "")"
        case .stillWorking:
            await notify(title: "Claude is still working on \(host.displayName)", body: "Parley stopped waiting. Open it to see how Claude is getting on.")
            dialog = "Claude is still working on \(host.displayName)."
        }
        return .result(dialog: dialog)
    }

    private func notify(title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = String(body.prefix(400))
        content.sound = .default
        try? await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}

// MARK: - Reading

@available(iOS 27.3, visionOS 27.3, *)
@AppIntent(.tool)
struct ReadClaudesReplyIntent: AppIntent {
    static let title: LocalizedStringResource = "Read Claude's Reply"
    static let description = IntentDescription(
        """
        Reads out the whole of Claude Code's latest reply on one of the person's servers. Code \
        blocks are mentioned rather than read. Use this when the person wants all of it.
        """)
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Server", description: "The server whose Claude Code replied. Leave empty for the one the person used last.")
    var server: ServerEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let text = SpokenText.from(markdown: try await lastReply(on: server))
        return .result(value: text, dialog: "\(text)")
    }
}

@available(iOS 27.3, visionOS 27.3, *)
@AppIntent(.tool)
struct SummarizeClaudesReplyIntent: AppIntent {
    static let title: LocalizedStringResource = "Summarise Claude's Reply"
    static let description = IntentDescription(
        """
        Gives a short spoken summary of Claude Code's latest reply on one of the person's \
        servers, made on the device. Use this when the person wants the gist, or the reply is \
        long and they didn't ask for all of it.
        """)
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(title: "Server", description: "The server whose Claude Code replied. Leave empty for the one the person used last.")
    var server: ServerEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let summary = try await ReplyReader.summary(of: try await lastReply(on: server))
        return .result(value: summary, dialog: "\(summary)")
    }
}

@available(iOS 27.3, visionOS 27.3, *)
@AppIntent(.tool)
struct ReadPartOfClaudesReplyIntent: AppIntent {
    static let title: LocalizedStringResource = "Read Part of Claude's Reply"
    static let description = IntentDescription(
        """
        Reads out only the parts of Claude Code's latest reply that are about a topic, found \
        on the device. Use this when the person asks what Claude said about something in \
        particular.
        """)
    static let authenticationPolicy: IntentAuthenticationPolicy = .requiresAuthentication

    @Parameter(
        title: "Topic",
        description: "What the person wants to hear about, in a few words, such as \"the tests\" or \"what to do next\".")
    var topic: String

    @Parameter(title: "Server", description: "The server whose Claude Code replied. Leave empty for the one the person used last.")
    var server: ServerEntity?

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        guard let part = try await ReplyReader.part(of: try await lastReply(on: server), about: topic) else {
            return .result(value: "", dialog: "Claude's reply doesn't say anything about \(topic).")
        }
        return .result(value: part, dialog: "\(part)")
    }
}
