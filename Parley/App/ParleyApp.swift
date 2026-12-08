import SwiftUI

@main
struct ParleyApp: App {
    private let model = AppModel.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environment(model.hosts)
                .environment(model.keys)
                .environment(model.prompter)
                .environment(model.prompter.known)
                .environment(model.sessions)
                .hostKeyPrompt(model.prompter)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await model.sessions.resumeDropped() }
            }
        }
    }
}

private struct HostKeyPromptModifier: ViewModifier {
    @Bindable var prompter: HostKeyPrompter

    func body(content: Content) -> some View {
        content.alert(
            "Trust This Server?",
            isPresented: Binding(
                get: { prompter.current != nil },
                set: { shown in if !shown { prompter.answer(false) } }
            ),
            presenting: prompter.current
        ) { _ in
            Button("Trust") { prompter.answer(true) }
            Button("Cancel", role: .cancel) { prompter.answer(false) }
        } message: { prompt in
            Text(
                "This is the first connection to \(prompt.hostLabel). Its \(prompt.keyType) host key is:\n\n\(prompt.fingerprint)\n\nTo check it, run ssh-keygen -lf on the server's /etc/ssh/ssh_host_*_key.pub files."
            )
        }
    }
}

extension View {
    func hostKeyPrompt(_ prompter: HostKeyPrompter) -> some View {
        modifier(HostKeyPromptModifier(prompter: prompter))
    }
}
