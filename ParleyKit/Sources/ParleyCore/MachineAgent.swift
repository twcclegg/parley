import Foundation

/// The one Claude Code agent on a server. It runs apart from any SSH connection, in the tmux
/// session `claude` when the server has tmux, so it keeps working while the phone is away and
/// can be watched with `tmux attach -t claude`. Parley connects to it rather than starting
/// Claude Code for each conversation. It can still fan out subagents of its own.
///
/// Its folder, `~/.parley/agent`, holds:
/// - `in`: a named pipe that is Claude Code's stdin. A `sleep` holds it open for writing, so
///   Claude Code doesn't see end-of-file when a connection writing to it drops.
/// - `out`: Claude Code's stdout, kept in full. A connection reads it from where it left off.
///   When Claude Code exits, a last line `{"type":"parley_exit","status":N}` is added.
/// - `instance`: this run's id. Each start gets a new one and a new `out`.
/// - `err`, `pid`, `run.sh` and `view.py`.
///
/// `~/.parley/agent-session` keeps the conversation's session id, so when the agent starts
/// again, after a reboot say, it carries on the same conversation.
///
/// The scripts are plain POSIX sh, so they work on macOS and Linux, with or without tmux.
public struct MachineAgent: Sendable, Equatable {
    /// This run of the agent.
    public let id: String

    public init(id: String) {
        self.id = id
    }

    /// The message type of the line added when Claude Code exits.
    public static let exitType = "parley_exit"
    /// The tmux session the agent runs in.
    public static let tmuxSession = "claude"

    public enum State: Equatable, Sendable {
        case running(MachineAgent)
        /// Ended; its output is still there to read.
        case exited(MachineAgent)
        case missing
    }

    // MARK: - Commands

    /// Prints `running <id>`, `exited <id>` or `missing`.
    public static var stateCommand: String {
        sh("""
        d=\(folder)
        if [ ! -f "$d/instance" ]; then echo missing
        elif [ -f "$d/pid" ] && kill -0 "$(cat "$d/pid")" 2>/dev/null; then echo "running $(cat "$d/instance")"
        else echo "exited $(cat "$d/instance")"; fi
        """)
    }

    public static func parseState(_ output: String) -> State {
        let words = output.split(whereSeparator: \.isWhitespace).map(String.init)
        guard words.count == 2 else { return .missing }
        switch words[0] {
        case "running", "started": return .running(MachineAgent(id: words[1]))
        case "exited": return .exited(MachineAgent(id: words[1]))
        default: return .missing
        }
    }

    /// Starts the agent unless it's running already, and prints `started <id>`, or `running
    /// <id>` for the one that was. Stops Claude Code that earlier versions of Parley left running.
    public static func startCommand(_ claude: ClaudeCommand, id: String = UUID().uuidString.lowercased()) -> String {
        var claude = claude
        claude.asMachineAgent = true
        // Inside run.sh, $d is the agent's folder. Claude Code runs in the background so its
        // pid can be recorded for stopping it; `exec` in its command line keeps that pid Claude's.
        //
        // Claude Code reads the fifo through `cat` and a plain pipe. Reading the fifo itself, once
        // idle it stops reading stdin for good when a single write of more than 8 KB arrives, so
        // a message with an image hung the run. Through a pipe it reads anything. `<&0` keeps
        // that pipe as its stdin, which a background command would otherwise lose. The `cat`
        // ends once nothing has the fifo open for writing.
        let script = """
            d="$1"
            PARLEY_RESUME=$(cat "$HOME/.parley/agent-session" 2>/dev/null)
            export PARLEY_RESUME
            sleep 2147483647 > "$d/in" &
            holder=$!
            cat "$d/in" | {
              \(claude.backgroundCommand) <&0 > "$d/out" 2> "$d/err" &
              claude=$!
              echo $claude > "$d/pid"
              viewer=
              if [ -t 1 ]; then
                if command -v python3 > /dev/null 2>&1; then
                  tail -n +1 -f "$d/out" | python3 -u "$d/view.py" &
                else
                  echo "Claude Code is running. Its output is in $d/out."
                fi
                viewer=$!
              fi
              wait $claude
              status=$?
              printf '{"type":"\(exitType)","status":%d}\\n' "$status" >> "$d/out"
              kill "$holder" $viewer 2>/dev/null
            }
            """
        return sh("""
            d=\(folder)
            if [ -f "$d/instance" ] && [ -f "$d/pid" ] && kill -0 "$(cat "$d/pid")" 2>/dev/null; then
              echo "running $(cat "$d/instance")"
              exit 0
            fi
            for r in "$HOME"/.parley/runs/*; do
              [ -f "$r/pid" ] && kill "$(cat "$r/pid")" 2>/dev/null
            done
            rm -rf "$HOME/.parley/runs"
            # The conversation to carry on: the one the last run reported.
            if [ -f "$d/out" ]; then
              s=$(grep -o '"session_id":"[^"]*"' "$d/out" | tail -n 1 | cut -d '"' -f 4)
              [ -n "$s" ] && printf '%s\\n' "$s" > "$HOME/.parley/agent-session"
            fi
            rm -rf "$d" && mkdir -p "$d" && mkfifo "$d/in" && : > "$d/out" || exit 1
            cat > "$d/run.sh" <<'PARLEY_RUN'
            \(script)
            PARLEY_RUN
            cat > "$d/view.py" <<'PARLEY_VIEW'
            \(viewer)
            PARLEY_VIEW
            echo \(id) > "$d/instance"
            # tmux may be where the login shell finds it, or in Homebrew's folders.
            p=$("${SHELL:-/bin/sh}" -lc 'printenv PATH' 2>/dev/null) && [ -n "$p" ] && PATH=$p
            PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
            export PATH
            if command -v tmux > /dev/null 2>&1; then
              tmux kill-session -t \(tmuxSession) 2>/dev/null
              tmux new-session -d -s \(tmuxSession) -n agent "sh \\"$d/run.sh\\" \\"$d\\"" || exit 1
            else
              nohup sh "$d/run.sh" "$d" > /dev/null 2>&1 < /dev/null &
            fi
            # Wait for its pid, so what's asked next sees it running.
            i=0
            while [ ! -f "$d/pid" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
            echo "started \(id)"
            """)
    }

    /// Streams Claude Code's output from `offset` bytes in, and keeps following it.
    public func followCommand(from offset: Int) -> String {
        Self.sh("exec tail -c +\(offset + 1) -f \(Self.folder)/out")
    }

    /// Prints Claude Code's output from `offset` bytes in, then exits.
    public func readCommand(from offset: Int) -> String {
        Self.sh("exec tail -c +\(offset + 1) \(Self.folder)/out")
    }

    /// Passes this connection's stdin to Claude Code.
    public var inputCommand: String {
        Self.sh("exec cat > \(Self.folder)/in")
    }

    /// The end of Claude Code's stderr, for saying why it stopped.
    public var errorsCommand: String {
        Self.sh("tail -c 2000 \(Self.folder)/err 2>/dev/null")
    }

    /// Stops Claude Code. Its conversation carries on when the agent next starts.
    public static var stopCommand: String {
        sh("""
        d=\(folder)
        [ -f "$d/pid" ] && kill "$(cat "$d/pid")" 2>/dev/null
        i=0
        while [ -f "$d/pid" ] && kill -0 "$(cat "$d/pid")" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
        exit 0
        """)
    }

    // MARK: - Pieces

    private static var folder: String { #""$HOME"/.parley/agent"# }

    /// SSH runs commands in the user's login shell, which may be zsh or fish; these scripts are
    /// written for sh, so hand them to it.
    private static func sh(_ script: String) -> String {
        "exec /bin/sh -c " + ClaudeCommand.quote(script)
    }

    /// Shows the conversation readably in the tmux window: what was sent, Claude's text, and
    /// the tools it runs.
    private static let viewer = """
        import json, sys
        for line in sys.stdin:
            try:
                m = json.loads(line)
            except ValueError:
                continue
            t = m.get("type")
            if t == "user" and m.get("isReplay"):
                c = m.get("message", {}).get("content")
                text = c if isinstance(c, str) else " ".join(b.get("text", "[image]" if b.get("type") == "image" else "") for b in c if isinstance(b, dict))
                if text.strip():
                    print("\\n\\033[1m> " + text.strip() + "\\033[0m\\n")
            elif t == "assistant" and not m.get("parent_tool_use_id"):
                for b in m.get("message", {}).get("content", []):
                    if b.get("type") == "text":
                        print(b["text"])
                    elif b.get("type") == "tool_use":
                        print("\\033[2m[" + b.get("name", "tool") + "]\\033[0m")
            elif t == "result":
                print("\\033[2m(done)\\033[0m")
            elif t == "parley_exit":
                print("Claude Code stopped.")
        """
}
