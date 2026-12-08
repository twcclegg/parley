import Foundation
import Testing
@testable import ParleyCore

@Suite struct SideShellTests {
    /// Runs the side shell's command as sshd would, with a stand-in login shell and tmux.
    private func run(withTmux: Bool) throws -> String {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        func script(_ name: String, _ body: String) throws {
            let url = bin.appendingPathComponent(name)
            try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        // The login shell: `-lc` runs a command (here, printing PATH); `-l` alone says so.
        try script("login-shell", "if [ \"$1\" = -lc ]; then PATH=\"\(bin.path):/usr/bin:/bin\"; eval \"$2\"; else echo \"login shell $*\"; fi\n")
        if withTmux { try script("tmux", "echo \"tmux $*\"\n") }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", SideShell.command]
        // The PATH sshd gives a non-login command doesn't include the stand-in tmux's folder.
        process.environment = ["HOME": home.path, "SHELL": bin.appendingPathComponent("login-shell").path, "PATH": "/usr/bin:/bin"]
        let stdout = Pipe()
        process.standardOutput = stdout
        try process.run()
        process.waitUntilExit()
        return String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    @Test func attachesToTheParleyTmuxSession() throws {
        #expect(try run(withTmux: true) == "tmux new-session -A -s parley\n")
    }

    // The command also looks in Homebrew's folders, so a Mac with tmux there can't hide it.
    @Test(.enabled(if: !["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].contains { FileManager.default.fileExists(atPath: $0) }))
    func fallsBackToTheLoginShellWithoutTmux() throws {
        #expect(try run(withTmux: false) == "login shell -l\n")
    }
}
