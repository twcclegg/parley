import ParleyCore
import SwiftUI

struct ChatView: View {
    @Bindable var session: ChatSession
    @State private var followsEnd = true
    @State private var showingAgentScreen = false
    @State private var showingShell = false
    @State private var showingAgents = false
    @State private var openAgent: ClaudeAgentInfo?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: a lazy stack guesses the heights of rows it hasn't laid out, so
                // scrolling to the end landed past the content, on a blank screen.
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(session.transcript.items) { item in
                        TranscriptItemView(item: item, session: session)
                            .id(item.id)
                    }
                    if let menu = session.screen.menu {
                        ScreenMenuCard(menu: menu, session: session) { showingAgentScreen = true }
                            .id("menu")
                    }
                    if showsWorking {
                        WorkingIndicator()
                            .id("working")
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            #if !os(visionOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
            .defaultScrollAnchor(.bottom)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 80
            } action: { _, atEnd in
                followsEnd = atEnd
            }
            .onChange(of: session.transcript.revision) {
                guard followsEnd else { return }
                proxy.scrollTo("end", anchor: .bottom)
            }
            .overlay {
                if session.transcript.items.isEmpty {
                    StartView(session: session)
                }
            }
        }
        // A bar rather than an inset, so the transcript fades out beneath it instead of
        // showing through the glass.
        .safeAreaBar(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                ConnectionBanner(session: session)
                if session.phase == .connected {
                    Composer(session: session)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(session.title).font(.headline)
                    Text(session.subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            if session.background == nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingAgents = true } label: {
                        Label("Agents", systemImage: "square.stack.3d.up")
                    }
                    .badge(session.waitingAgents)
                    .accessibilityValue(session.waitingAgents > 0 ? "\(session.waitingAgents) waiting for you" : "")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Terminal", systemImage: "apple.terminal") {
                    Button("Claude's Screen", systemImage: "sparkles.rectangle.stack") { showingAgentScreen = true }
                    Button("Shell", systemImage: "terminal") { showingShell = true }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingShell) {
            ShellView(shell: session.shell, hostName: session.host.displayName)
                .presentationDetents([.large, .medium])
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        .sheet(isPresented: $showingAgentScreen) {
            ShellView(shell: session.agentTerminal, hostName: session.background == nil ? "Claude on \(session.host.displayName)" : session.title)
                .presentationDetents([.large, .medium])
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        .sheet(isPresented: $showingAgents) {
            AgentsView(session: session) { agent in
                showingAgents = false
                openAgent = agent
            }
            .presentationDetents([.medium, .large])
        }
        .navigationDestination(item: $openAgent) { agent in
            ChatView(session: AppModel.shared.session(for: session.host, agent: agent))
        }
        .environment(\.runInShell) { command in
            session.shell.insert(command)
            showingShell = true
        }
        .task {
            // There's one agent per server: always connect to it.
            if session.phase == .idle { await session.start() }
        }
    }

    private var showsWorking: Bool {
        guard session.isWorking, !session.hasPendingQuestion else { return false }
        // While text is streaming in, the text itself shows that Claude is working.
        if case .assistant(let text) = session.transcript.items.last?.kind, !text.isEmpty { return false }
        return true
    }

}

/// Shown before there's anything in the conversation.
private struct StartView: View {
    let session: ChatSession

    var body: some View {
        switch session.phase {
        case .idle:
            ProgressView("Connecting to \(session.host.displayName)…")
        case .connecting:
            ProgressView("Connecting to \(session.host.displayName)…")
        case .connected:
            ContentUnavailableView(
                "Ready",
                systemImage: "sparkles",
                description: Text("Ask Claude to do something in \(session.directory).")
            )
        case .ended:
            EmptyView()
        }
    }
}

/// Connection state, when it needs your attention.
private struct ConnectionBanner: View {
    let session: ChatSession

    var body: some View {
        switch session.phase {
        case .connecting where !session.transcript.items.isEmpty:
            HStack(spacing: 8) {
                ProgressView()
                Text("Connecting…")
            }
            .font(.subheadline)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .parleyGlass()
        case .ended:
            HStack(spacing: 12) {
                Text("Disconnected").font(.subheadline)
                Button("Reconnect") { Task { await session.start() } }
                    .buttonStyle(.parleyGlassProminent)
            }
            .padding(.leading, 16)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .parleyGlass()
            .padding(.bottom, 8)
        default:
            EmptyView()
        }
    }
}

private struct WorkingIndicator: View {
    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text("Working…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}
