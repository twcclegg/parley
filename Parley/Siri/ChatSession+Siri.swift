import Foundation
import ParleyCore

/// What became of a message sent from Siri.
enum TurnOutcome {
    case finished
    /// Claude is waiting for you to allow a tool or answer a question.
    case needsYou
    case ended(String?)
    case stillWorking
}

extension ChatSession {
    /// Connects for an action Siri runs, to the server's agent. Starts the agent if it isn't
    /// running only when `starting`.
    func connectForSiri(starting: Bool) async throws {
        for _ in 0..<60 where phase == .connecting {
            try await Task.sleep(for: .milliseconds(500))
        }
        switch phase {
        case .connected:
            return
        case .connecting:
            throw SiriError.couldNotConnect(nil)
        case .idle, .ended:
            guard hasRunOnServer || starting else { return }
            await start()
        }
        if case .ended(let reason) = phase { throw SiriError.couldNotConnect(reason) }
        guard phase == .connected else { throw SiriError.couldNotConnect(nil) }
    }

    /// Waits for Claude to finish the turn, calling `update` about once a second with what
    /// it's doing.
    func waitForTurn(timeout: Duration, update: (String) -> Void) async throws -> TurnOutcome {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if case .ended(let reason) = phase { return .ended(reason) }
            if transcript.isWaitingForYou { return .needsYou }
            if !transcript.isBusy { return .finished }
            update(currentActivity)
            try await Task.sleep(for: .seconds(1))
        }
        return .stillWorking
    }

    private var currentActivity: String {
        switch transcript.items.last?.kind {
        case .tool(let call): "Running \(call.name)"
        case .thinking: "Thinking"
        case .assistant: "Writing"
        default: "Working"
        }
    }
}
