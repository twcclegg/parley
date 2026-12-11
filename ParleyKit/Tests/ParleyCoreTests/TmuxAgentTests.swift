import Foundation
import Testing
@testable import ParleyCore

@Suite struct AgentScreenTests {
    @Test func readsAMenuWithAHint() {
        let screen = """
            ─────────────────────────────────────────
             Accessing workspace:
             /home/someone/agent
             Quick safety check: Is this a project you created or one you trust?
             Claude Code'll be able to read, edit, and execute files here.
             Security guide
             ❯ No, exit
               Yes, I trust this folder
             Enter to confirm · Esc to cancel

            """
        let menu = AgentScreen.parse(screen).menu
        #expect(menu?.options == ["No, exit", "Yes, I trust this folder"])
        #expect(menu?.selected == 0)
        #expect(menu?.prompt.hasPrefix("Accessing workspace:") == true)
        #expect(menu?.prompt.hasSuffix("Security guide") == true)
        #expect(menu?.keys(choosing: 1) == ["Down", "Enter"])
        #expect(menu?.keys(choosing: 0) == ["Enter"])
    }

    @Test func readsANumberedPermissionPromptInABox() {
        let screen = """
            ╭──────────────────────────────────────────╮
            │ Bash command                             │
            │                                          │
            │   rm -rf build                           │
            │   Remove the build folder                │
            │                                          │
            │ Do you want to proceed?                  │
            │   1. Yes                                 │
            │ ❯ 2. Yes, and don't ask again for rm     │
            │   3. No, and tell Claude what to do (esc)│
            ╰──────────────────────────────────────────╯
            """
        let menu = AgentScreen.parse(screen).menu
        #expect(menu?.options == ["1. Yes", "2. Yes, and don't ask again for rm", "3. No, and tell Claude what to do (esc)"])
        #expect(menu?.selected == 1)
        #expect(menu?.prompt == "Bash command\nrm -rf build\nRemove the build folder\nDo you want to proceed?")
        #expect(menu?.keys(choosing: 0) == ["Up", "Enter"])
    }

    @Test func pastMessagesAndThePromptAreNotMenus() {
        let screen = """
            ❯ What's your IP?
              Ran 1 shell command
            ● It's 192.168.1.2.
            ✻ Sautéed for 7s · done 3:22 PM
            ────────────────────────────────── agent ─
            ❯ 
            ──────────────────────────────────────────
              ⏵⏵ auto mode on (shift+tab to cycle)
            """
        #expect(AgentScreen.parse(screen) == AgentScreen())
    }

    @Test func seesWhenClaudeIsWorking() {
        #expect(AgentScreen.parse("✻ Thinking… (12s · esc to interrupt)\n❯ ").isWorking)
    }
}

@Suite struct SessionLogTests {
    @Test func turnsTheEndOfATurnIntoAResult() {
        let line: JSON = ["type": "system", "subtype": "turn_duration", "durationMs": .number(1200)]
        #expect(SessionLog.message(from: line) == ["type": "result", "subtype": "success"])
    }

    @Test func skipsWhatParleyDoesntShow() {
        let sidechain: JSON = ["type": "assistant", "isSidechain": true, "message": ["content": []]]
        let meta: JSON = ["type": "user", "isMeta": true, "message": ["content": "Caveat"]]
        let command: JSON = ["type": "user", "message": ["content": "<command-name>/clear</command-name>"]]
        let bookkeeping: JSON = ["type": "file-history-snapshot"]
        let status: JSON = ["type": "system", "subtype": "bridge_status"]
        for line in [sidechain, meta, command, bookkeeping, status] {
            #expect(SessionLog.message(from: line) == nil)
        }
        let typed: JSON = ["type": "user", "message": ["role": "user", "content": "hello"]]
        #expect(SessionLog.message(from: typed) == typed)
    }

    @Test func aConversationReadFromTheFileEndsIdle() {
        var transcript = Transcript()
        let lines: [JSON] = [
            ["type": "user", "message": ["role": "user", "content": "What's your IP?"]],
            ["type": "assistant", "message": ["id": "m1", "role": "assistant", "content": [["type": "text", "text": "It's 192.168.1.2."]], "stop_reason": "end_turn"]],
            ["type": "system", "subtype": "turn_duration"],
        ]
        for line in lines {
            if let message = SessionLog.message(from: line) { _ = transcript.apply(message) }
            if line["type"]?.string == "user" { #expect(transcript.isBusy) }
        }
        #expect(!transcript.isBusy)
        #expect(transcript.lastReply == "It's 192.168.1.2.")
    }
}

@Suite struct TmuxAgentTests {
    @Test func readsWhereTheTranscriptIs() {
        #expect(TmuxAgent.parseLocation("1234 /home/a/.claude/projects/-home-a-agent/s.jsonl\n")
            == .file(path: "/home/a/.claude/projects/-home-a-agent/s.jsonl", size: 1234))
        #expect(TmuxAgent.parseLocation("none\n") == .none)
        #expect(TmuxAgent.parseLocation("missing\n") == .noSession)
    }
}

@Suite struct ClaudeAgentInfoTests {
    @Test func readsTheAgentList() throws {
        let output = """
            [
              {"id": "be9a5d99", "cwd": "/home/a/git/fleet", "kind": "background", "startedAt": 1, "sessionId": "be9a5d99-2a2a", "name": "Fleet (2)", "state": "blocked"},
              {"pid": 84436, "cwd": "/home/a/agent", "kind": "interactive", "startedAt": 2, "sessionId": "0f63469d", "name": "agent-36", "status": "busy"}
            ]
            """
        let agents = ClaudeAgentInfo.parse(output)
        #expect(agents.count == 2)
        #expect(agents[0].isBackground && agents[0].isWaitingForYou && agents[0].displayName == "Fleet (2)")
        #expect(!agents[1].isBackground && agents[1].status == "busy")
        let tmux = try #require(TmuxAgent.background(agents[0]))
        #expect(tmux.session == "parley-be9a5d99" && tmux.sessionId == "be9a5d99-2a2a" && tmux.isBackground)
        #expect(TmuxAgent.background(agents[1]) == nil)
        #expect(ClaudeAgentInfo.parse("not json").isEmpty)
    }
}

@Suite struct FileAttachmentTests {
    @Test func keepsNamesInsideTheUploadFolder() {
        #expect(FileAttachment.safeName("report.zip") == "report.zip")
        #expect(FileAttachment.safeName("../../.ssh/authorized_keys") == "-..-.ssh-authorized_keys")
        #expect(FileAttachment.safeName(".hidden") == "hidden")
        #expect(FileAttachment.safeName("  ") == "file")
    }

    @Test func savesUploadsUnderTheirOwnName() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", TmuxAgent.uploadCommand(name: "it's here.zip", folder: "abc123")]
        process.environment = ["HOME": home.path, "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data("PK".utf8))
        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        let path = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(path == home.path + "/.parley/uploads/abc123/it's here.zip\n")
        #expect(try String(contentsOfFile: home.path + "/.parley/uploads/abc123/it's here.zip", encoding: .utf8) == "PK")
    }
}
