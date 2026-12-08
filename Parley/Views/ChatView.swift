import ParleyCore
import SwiftUI

struct ChatView: View {
    @Bindable var session: ChatSession
    @State private var followsEnd = true
    @State private var confirmingRestart = false
    @State private var showingShell = false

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
                    Text(session.host.displayName).font(.headline)
                    Text(session.host.directory).font(.caption).foregroundStyle(.secondary)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Shell", systemImage: "apple.terminal") { showingShell = true }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu("Conversation", systemImage: "ellipsis") {
                    Picker(selection: permissionModeBinding) {
                        ForEach(PermissionMode.allCases) { mode in
                            Text(mode.title).tag(Optional(mode))
                        }
                    } label: {
                        Label("Permissions", systemImage: "hand.raised")
                    }
                    .pickerStyle(.menu)
                    if session.phase == .connected {
                        Button("Restart Claude", systemImage: "arrow.clockwise", role: .destructive) {
                            confirmingRestart = true
                        }
                    }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingShell) {
            ShellView(shell: session.shell, hostName: session.host.displayName)
                .presentationDetents([.large, .medium])
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        .environment(\.runInShell) { command in
            session.shell.insert(command)
            showingShell = true
        }
        .confirmationDialog("Restart Claude?", isPresented: $confirmingRestart, titleVisibility: .visible) {
            Button("Restart Claude", role: .destructive) { Task { await session.restartAgent() } }
        } message: {
            Text("Claude Code stops what it's doing on \(session.host.displayName) and starts again, carrying on the same conversation. Use this when it's stuck.")
        }
        .task {
            // There's one agent per server: always connect to it, starting it if need be.
            if session.phase == .idle { await session.start() }
        }
    }

    private var showsWorking: Bool {
        guard session.transcript.isBusy, !session.hasPendingQuestion else { return false }
        // While text is streaming in, the text itself shows that Claude is working.
        if case .assistant(let text) = session.transcript.items.last?.kind, !text.isEmpty { return false }
        return true
    }

    private var permissionModeBinding: Binding<PermissionMode?> {
        Binding(
            get: { PermissionMode(rawValue: session.transcript.permissionMode ?? session.host.permissionMode ?? "") },
            set: { mode in if let mode { Task { await session.setPermissionMode(mode) } } }
        )
    }
}

/// Shown before the first message: start fresh or pick up where you left off.
private struct StartView: View {
    let session: ChatSession

    var body: some View {
        switch session.phase {
        case .idle:
            ProgressView("Connecting to \(session.host.hostname)…")
        case .connecting:
            ProgressView("Connecting to \(session.host.hostname)…")
        case .connected:
            ContentUnavailableView(
                "Ready",
                systemImage: "sparkles",
                description: Text("Ask Claude to do something in \(session.host.directory).")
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
                Text(session.hasRunOnServer ? "Disconnected · still running" : "Disconnected").font(.subheadline)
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
