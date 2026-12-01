import Foundation

/// The command for Parley's side shell: a tmux session when the server has tmux, so whatever
/// runs there outlives the connection, and reconnecting (from this device or another) picks it
/// up again. Without tmux it's the user's login shell, as plain `ssh` gives.
public enum SideShell {
    /// The tmux session every Parley device shares on a server.
    public static let sessionName = "parley"

    /// Run as an SSH exec request on a pseudo-terminal.
    public static var command: String {
        // The login shell's PATH finds tmux wherever it was installed (Homebrew, ~/.local/bin).
        // printenv works in any shell, fish included; the rest is plain sh.
        let script = """
            p=$("${SHELL:-/bin/sh}" -lc 'printenv PATH' 2>/dev/null) && [ -n "$p" ] && PATH=$p
            PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
            export PATH
            if command -v tmux >/dev/null 2>&1; then exec tmux new-session -A -s \(sessionName); fi
            exec "${SHELL:-/bin/sh}" -l
            """
        return "exec /bin/sh -c " + ClaudeCommand.quote(script)
    }
}
