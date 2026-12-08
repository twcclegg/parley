import Foundation

/// The machine's Claude Code agent: the ordinary interactive Claude Code, kept running in a
/// tmux session by a service on the server. Someone at the machine uses it with
/// `tmux attach -t agent`, and Remote Control where the server has it.
///
/// Parley reads the conversation from the transcript Claude Code saves as it goes, in
/// `~/.claude/projects/<folder>/<session>.jsonl`, and types into the session as someone at
/// the keyboard would. Prompts on the screen, such as a request to allow a tool, it reads
/// from the pane and answers with keys.
public struct TmuxAgent: Sendable, Equatable {
    /// The tmux session Claude Code runs in.
    public var session: String

    public init(session: String = "agent") {
        self.session = session.isEmpty ? "agent" : session
    }

    /// Where the agent's conversation is saved.
    public enum Transcript: Equatable, Sendable {
        /// The file and its size in bytes.
        case file(path: String, size: Int)
        /// Claude Code is running but hasn't saved a conversation yet.
        case none
        /// No such tmux session: the agent isn't running.
        case noSession
    }

    // MARK: - Commands

    /// Prints `<size> <path>` for the agent's transcript, or `none`, or `missing`.
    public var locateCommand: String {
        Self.sh("""
            tmux has-session -t \(target) 2>/dev/null || { echo missing; exit 0; }
            dir=$(tmux display-message -p -t \(target) '#{pane_current_path}')
            projects="$HOME/.claude/projects/$(printf '%s' "$dir" | sed 's/[^A-Za-z0-9]/-/g')"
            f=$(ls -t "$projects"/*.jsonl 2>/dev/null | head -n 1)
            [ -n "$f" ] || { echo none; exit 0; }
            echo "$(wc -c < "$f" | tr -d ' ') $f"
            """)
    }

    public static func parseLocation(_ output: String) -> Transcript {
        let line = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if line == "none" { return .none }
        guard let space = line.firstIndex(of: " "), let size = Int(line[..<space]) else { return .noSession }
        return .file(path: String(line[line.index(after: space)...]), size: size)
    }

    /// Streams the transcript from `offset` bytes in, and keeps following it.
    public func followCommand(path: String, from offset: Int) -> String {
        Self.sh("exec tail -c +\(offset + 1) -f \(ClaudeCommand.quote(path))")
    }

    /// Types what arrives on stdin into Claude Code's prompt, then presses Return. It goes in
    /// as a paste, so a message of several lines stays one message.
    public var typeCommand: String {
        Self.sh("""
            tmux load-buffer -b parley - && tmux paste-buffer -p -d -b parley -t \(target) || exit 1
            sleep 0.3
            tmux send-keys -t \(target) Enter
            """)
    }

    /// Presses keys in the session, by tmux's names: `Escape`, `Enter`, `Up`, `Down`, `1`.
    public func keysCommand(_ keys: [String]) -> String {
        Self.sh("tmux send-keys -t \(target) " + keys.map(ClaudeCommand.quote).joined(separator: " "))
    }

    /// Prints what the session's screen shows now.
    public var screenCommand: String {
        Self.sh("exec tmux capture-pane -p -t \(target)")
    }

    /// Saves what arrives on stdin as `~/.parley/uploads/<name>` and prints its path, for
    /// handing Claude a picture by its path.
    public static func uploadCommand(name: String) -> String {
        sh("""
            d="$HOME/.parley/uploads"
            mkdir -p "$d" && cat > "$d"/\(ClaudeCommand.quote(name)) && printf '%s\\n' "$d"/\(ClaudeCommand.quote(name))
            """)
    }

    /// Opens the session itself, for a terminal: the same screen as at the machine.
    public var attachCommand: String {
        Self.sh("exec tmux attach -t \(target)")
    }

    // MARK: - Pieces

    private var target: String { ClaudeCommand.quote(session) }

    /// SSH runs commands in the user's login shell, which may be zsh or fish; these scripts are
    /// written for sh, so hand them to it. tmux may be where the login shell finds it, or in
    /// Homebrew's folders, which a plain SSH command doesn't have on its PATH.
    private static func sh(_ script: String) -> String {
        let setup = """
            p=$("${SHELL:-/bin/sh}" -lc 'printenv PATH' 2>/dev/null) && [ -n "$p" ] && PATH=$p
            PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
            export PATH
            """
        return "exec /bin/sh -c " + ClaudeCommand.quote(setup + "\n" + script)
    }
}

/// What Claude Code's screen shows that the transcript doesn't: whether it's working, and a
/// menu waiting for an answer, such as a request to allow a tool.
public struct AgentScreen: Equatable, Sendable {
    public var isWorking = false
    public var menu: Menu?

    public struct Menu: Equatable, Sendable {
        /// What the menu asks, with the lines above it that say what it's about.
        public var prompt: String
        public var options: [String]
        /// The option the cursor is on.
        public var selected: Int

        /// The keys that choose an option: move the cursor to it, then confirm.
        public func keys(choosing option: Int) -> [String] {
            let steps = option - selected
            return Array(repeating: steps > 0 ? "Down" : "Up", count: abs(steps)) + ["Enter"]
        }
    }

    public init(isWorking: Bool = false, menu: Menu? = nil) {
        self.isWorking = isWorking
        self.menu = menu
    }

    public static func parse(_ screen: String) -> AgentScreen {
        let raw = screen.components(separatedBy: "\n")
        let lines = raw.map(clean)
        var result = AgentScreen()
        result.isWorking = lines.contains { $0.localizedCaseInsensitiveContains("esc to interrupt") }

        // A menu is a run of options, one marked with ❯. The others start in the same column as
        // the marked one's text. A hint below about confirming or cancelling, or numbered
        // options, tell it from a past message or the prompt line, which also start with ❯.
        guard let cursor = lines.lastIndex(where: { $0.hasPrefix("❯ ") && $0.count > 2 }),
            let marker = raw[cursor].range(of: "❯ ")
        else { return result }
        let column = raw[cursor].distance(from: raw[cursor].startIndex, to: marker.upperBound)
        func isOption(_ index: Int) -> Bool {
            let line = raw[index]
            guard line.count > column, !lines[index].isEmpty else { return false }
            let lead = line.prefix(column)
            let text = line.dropFirst(column)
            return lead.allSatisfy { " │┃║".contains($0) } && text.first.map { !$0.isWhitespace } == true
        }
        var first = cursor
        while first > 0, isOption(first - 1) { first -= 1 }
        var last = cursor
        while last + 1 < lines.count, isOption(last + 1) { last += 1 }
        let below = lines[(last + 1)...].prefix(4)
        let hinted = below.contains { line in
            ["Enter to confirm", "Esc to cancel", "to cancel", "to select"].contains { line.localizedCaseInsensitiveContains($0) }
        }
        let options = lines[first...last].map { $0.hasPrefix("❯ ") ? String($0.dropFirst(2)) : $0 }
        let numbered = options.allSatisfy { $0.first?.isNumber == true }
        guard hinted || (numbered && last > first) else { return result }

        var above: [String] = []
        var index = first - 1
        while index >= 0, above.count < 8 {
            let line = lines[index]
            if !line.isEmpty, line.allSatisfy({ "─━═-".contains($0) }) { break }
            if !line.isEmpty { above.insert(line, at: 0) }
            index -= 1
        }
        result.menu = Menu(prompt: above.joined(separator: "\n"), options: options, selected: cursor - first)
        return result
    }

    /// A line without the box drawing round it, trimmed.
    private static func clean(_ line: String) -> String {
        line.trimmingCharacters(in: CharacterSet(charactersIn: "│┃║╭╮╰╯ ").union(.whitespaces))
    }

}

/// Claude Code's saved transcript, read as the stream-json messages `Transcript` understands.
public enum SessionLog {
    /// The message for one line of the transcript file, or nil for a line Parley doesn't show:
    /// bookkeeping, subagents' own messages, and Claude Code's notes to itself.
    public static func message(from line: JSON) -> JSON? {
        switch line["type"]?.string {
        case "user", "assistant":
            if line["isSidechain"]?.bool == true || line["isMeta"]?.bool == true { return nil }
            if line["type"]?.string == "user", case .string(let text)? = line["message"]?["content"],
                text.hasPrefix("<")
            {
                // Slash commands and their output, wrapped in tags.
                return nil
            }
            return line
        case "system":
            switch line["subtype"]?.string {
            // Written when a turn ends: what Claude Code's live output calls the result.
            case "turn_duration": return ["type": "result", "subtype": "success"]
            case "compact_boundary": return line
            default: return nil
            }
        default:
            return nil
        }
    }
}
