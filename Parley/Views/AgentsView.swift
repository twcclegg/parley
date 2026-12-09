import ParleyCore
import SwiftUI

/// The machine's background agents: sessions Claude Code runs on its own, as its agent view
/// lists them. Opening one shows its conversation, to read and answer like the main agent's.
struct AgentsView: View {
    let session: ChatSession
    let open: (ClaudeAgentInfo) -> Void
    @State private var loading = true

    var body: some View {
        NavigationStack {
            List {
                ForEach(session.backgroundAgents) { agent in
                    Button { open(agent) } label: { AgentRow(agent: agent) }
                        .foregroundStyle(.primary)
                }
            }
            .overlay {
                if session.backgroundAgents.isEmpty {
                    if loading {
                        ProgressView()
                    } else {
                        ContentUnavailableView(
                            "No Background Agents",
                            systemImage: "square.stack.3d.up",
                            description: Text("Agents Claude starts in the background on \(session.host.displayName) show here."))
                    }
                }
            }
            .navigationTitle("Agents")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await session.refreshAgents() }
            .task {
                await session.refreshAgents()
                loading = false
            }
        }
    }
}

private struct AgentRow: View {
    let agent: ClaudeAgentInfo

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(agent.displayName).font(.body)
                Text((agent.cwd as NSString).abbreviatingWithTildeInPath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let state = agent.state {
                Text(agent.isWaitingForYou ? "Waiting for you" : state.capitalized)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(agent.isWaitingForYou ? Color.orange.opacity(0.2) : Color.secondary.opacity(0.15), in: .capsule)
                    .foregroundStyle(agent.isWaitingForYou ? .orange : .secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
