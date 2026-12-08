import ParleyCore
import SwiftUI

struct TranscriptItemView: View {
    let item: TranscriptItem
    let session: ChatSession

    var body: some View {
        switch item.kind {
        case .user(let text, let images):
            UserBubble(text: text, images: images)
        case .assistant(let text):
            if !text.isEmpty { MarkdownText(text: text) }
        case .thinking(let text):
            if !text.isEmpty { ThinkingView(text: text) }
        case .tool(let call):
            ToolCallView(call: call)
        case .permission, .question:
            // Claude asks on its screen instead: see ScreenMenuCard.
            EmptyView()
        case .notice(let text, let isError):
            Text(text)
                .font(.footnote)
                .foregroundStyle(isError ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .frame(maxWidth: .infinity)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
        }
    }
}

private struct UserBubble: View {
    let text: String
    let images: [ImageAttachment]

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(images) { AttachmentThumbnail(attachment: $0) }
                    }
                }
                .defaultScrollAnchor(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            if !text.isEmpty {
                HStack {
                    Spacer(minLength: 48)
                    Text(text)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.tint.opacity(0.18), in: .rect(cornerRadius: 20))
                }
            }
        }
    }
}

private struct ThinkingView: View {
    let text: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                Label("Thinking", systemImage: expanded ? "chevron.down" : "chevron.right")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            if expanded {
                Text(text)
                    .font(.subheadline)
                    .italic()
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }
}

private struct ToolCallView: View {
    let call: ToolCall
    @State private var expanded = false
    @Environment(\.runInShell) private var runInShell

    private var command: String? {
        call.name == "Bash" ? call.input["command"]?.string : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: icon)
                        .foregroundStyle(.secondary)
                        .frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(call.name).font(.subheadline.weight(.semibold))
                        if !call.summary.isEmpty {
                            Text(call.summary)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(expanded ? nil : 1)
                        }
                    }
                    Spacer(minLength: 0)
                    status
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if !call.resultImages.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(call.resultImages) { AttachmentThumbnail(attachment: $0) }
                    }
                }
            }
            if expanded, let result = call.result, !result.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(result.count > 6000 ? String(result.prefix(6000)) + "\n…" : result)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(call.isError ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                        .textSelection(.enabled)
                        .padding(10)
                }
                .background(.background.secondary, in: .rect(cornerRadius: 10))
            }
        }
        .padding(12)
        .background(.fill.quaternary, in: .rect(cornerRadius: 16))
        .contextMenu {
            if let command {
                Button("Copy Command", systemImage: "doc.on.doc") { UIPasteboard.general.string = command }
                if let runInShell {
                    Button("Run in Shell", systemImage: "apple.terminal") { runInShell(command) }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var status: some View {
        if call.result == nil {
            ProgressView().controlSize(.small)
        } else if call.isError {
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red).accessibilityLabel("Failed")
        } else {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Done")
        }
    }

    private var icon: String {
        switch call.name {
        case "Bash", "BashOutput": "terminal"
        case "Read": "doc.text"
        case "Write": "doc.badge.plus"
        case "Edit", "MultiEdit", "NotebookEdit": "pencil"
        case "Grep", "Glob": "magnifyingglass"
        case "WebFetch", "WebSearch": "globe"
        case "Task", "Agent": "person.2"
        case "TodoWrite": "checklist"
        default: "wrench.and.screwdriver"
        }
    }
}

/// A menu on Claude's screen waiting for an answer, such as a request to allow a tool, with
/// its options as buttons. Choosing one presses the keys someone at the machine would.
struct ScreenMenuCard: View {
    let menu: AgentScreen.Menu
    let session: ChatSession
    var openTerminal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Claude is asking", systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
            if !menu.prompt.isEmpty {
                Text(menu.prompt)
                    .font(.callout)
                    .textSelection(.enabled)
            }
            ForEach(Array(menu.options.enumerated()), id: \.offset) { index, option in
                Button {
                    Task { await session.choose(index) }
                } label: {
                    Text(option)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(ParleyGlassButtonStyle(prominent: index == menu.selected))
            }
            Button("Open Claude's Screen", systemImage: "apple.terminal", action: openTerminal)
                .font(.footnote)
        }
        .padding(14)
        .parleyGlass()
    }
}
