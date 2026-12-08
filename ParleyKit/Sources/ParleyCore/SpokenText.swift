import Foundation

extension Transcript {
    /// Claude's reply to the last message sent: the text of every message Claude wrote since,
    /// joined. Nil before Claude has written anything.
    public var lastReply: String? {
        let afterLastUser = items.lastIndex { item in
            if case .user = item.kind { true } else { false }
        }.map { $0 + 1 } ?? items.startIndex
        let texts = items[afterLastUser...].compactMap { item -> String? in
            guard case .assistant(let text) = item.kind else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return texts.isEmpty ? nil : texts.joined(separator: "\n\n")
    }

    /// Whether Claude is waiting for you to allow a tool or answer a question.
    public var isWaitingForYou: Bool {
        items.contains { item in
            switch item.kind {
            case .permission(let request): request.state == .pending
            case .question(let request): request.state == .pending
            default: false
            }
        }
    }
}

/// A part of a reply: everything under one heading, or one paragraph when there are no headings.
public struct ReplySection: Sendable, Equatable {
    public var heading: String?
    public var markdown: String

    public init(heading: String?, markdown: String) {
        self.heading = heading
        self.markdown = markdown
    }
}

/// Claude's Markdown, made into text for Siri to read aloud.
public enum SpokenText {
    /// Plain text for reading aloud. Code blocks become a short note, since reading code out
    /// helps nobody; headings become sentences; formatting marks, list bullets and link
    /// addresses go.
    public static func from(markdown: String) -> String {
        var out: [String] = []
        var codeLines: Int?
        for line in markdown.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                if let count = codeLines {
                    out.append(count == 1 ? "(One line of code.)" : "(\(count) lines of code.)")
                    codeLines = nil
                } else {
                    codeLines = 0
                }
                continue
            }
            if let count = codeLines {
                codeLines = count + 1
                continue
            }
            if trimmed.isEmpty {
                out.append("")
                continue
            }
            if isTableRule(trimmed) { continue }
            var text = trimmed
            if let heading = headingText(trimmed) {
                text = heading
                if let last = text.last, !".:?!".contains(last) { text += "." }
            } else if text.hasPrefix("|") {
                text = text.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }.joined(separator: ", ")
            } else {
                text = withoutListMarker(text)
                if text.hasPrefix(">") { text = String(text.drop { $0 == ">" || $0 == " " }) }
            }
            out.append(inline(text))
        }
        // An unclosed code block still gets its note.
        if let count = codeLines, count > 0 {
            out.append(count == 1 ? "(One line of code.)" : "(\(count) lines of code.)")
        }
        return collapseBlankLines(out).joined(separator: "\n")
    }

    /// The reply's parts. A reply with headings splits at each heading, and any text before the
    /// first one is a part of its own; a reply without splits at blank lines, keeping each code
    /// block with the paragraph before it.
    public static func sections(of markdown: String) -> [ReplySection] {
        let lines = markdown.components(separatedBy: "\n")
        var inCode = false
        var hasHeadings = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") { inCode.toggle(); continue }
            if !inCode, headingText(trimmed) != nil { hasHeadings = true; break }
        }

        var sections: [ReplySection] = []
        var heading: String?
        var current: [String] = []
        func flush() {
            let body = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty || heading != nil { sections.append(ReplySection(heading: heading, markdown: body)) }
            current = []
            heading = nil
        }

        inCode = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let fence = trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~")
            if !inCode && !fence {
                if hasHeadings, let text = headingText(trimmed) {
                    flush()
                    heading = text
                    continue
                }
                if !hasHeadings, trimmed.isEmpty {
                    flush()
                    continue
                }
            }
            if fence {
                inCode.toggle()
                // A code block belongs to the paragraph before it, if there is one.
                if inCode, !hasHeadings, current.isEmpty, let last = sections.popLast() {
                    current = [last.markdown, ""]
                    heading = last.heading
                }
            }
            current.append(line)
        }
        flush()
        return sections
    }

    // MARK: - Pieces

    static func headingText(_ line: String) -> String? {
        guard line.hasPrefix("#") else { return nil }
        let hashes = line.prefix { $0 == "#" }
        guard hashes.count <= 6 else { return nil }
        let rest = line.dropFirst(hashes.count)
        guard rest.first == " " else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : inline(text)
    }

    private static func isTableRule(_ line: String) -> Bool {
        line.hasPrefix("|") && line.allSatisfy { "|-: ".contains($0) }
    }

    private static func withoutListMarker(_ line: String) -> String {
        for marker in ["- [ ] ", "- [x] ", "- ", "* ", "+ "] where line.hasPrefix(marker) {
            return String(line.dropFirst(marker.count))
        }
        if let match = line.firstMatch(of: #/^\d+[.)] /#) {
            return String(line[match.range.upperBound...])
        }
        return line
    }

    /// Links keep their text, images their description; code spans, emphasis and strikethrough
    /// lose their marks.
    static func inline(_ text: String) -> String {
        var text = text
        text.replace(#/!\[([^\]]*)\]\([^)]*\)/#) { $0.output.1 }
        text.replace(#/\[([^\]]+)\]\([^)]*\)/#) { $0.output.1 }
        text.replace(#/`([^`]*)`/#) { $0.output.1 }
        text.replace(#/\*\*([^*]+)\*\*/#) { $0.output.1 }
        text.replace(#/__([^_]+)__/#) { $0.output.1 }
        text.replace(#/~~([^~]+)~~/#) { $0.output.1 }
        // Swift's own regexes have no lookbehind, which keeps 2 * 3 * 4 and snake_case intact.
        for emphasis in [Self.starEmphasis, Self.underscoreEmphasis] {
            text = emphasis.stringByReplacingMatches(
                in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1")
        }
        return text
    }

    nonisolated(unsafe) private static let starEmphasis = try! NSRegularExpression(
        pattern: #"(?<![\w*])\*([^*\s][^*]*?)\*(?![\w*])"#)
    nonisolated(unsafe) private static let underscoreEmphasis = try! NSRegularExpression(
        pattern: #"(?<!\w)_([^_\s][^_]*?)_(?!\w)"#)

    private static func collapseBlankLines(_ lines: [String]) -> [String] {
        var out: [String] = []
        for line in lines where !(line.isEmpty && (out.last?.isEmpty ?? true)) {
            out.append(line)
        }
        while out.last?.isEmpty == true { out.removeLast() }
        return out
    }
}
