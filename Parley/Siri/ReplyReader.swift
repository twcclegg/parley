import Foundation
import FoundationModels
import ParleyCore

/// Summarises Claude's replies, or finds the part about something, with the on-device model.
/// Nothing leaves the phone.
@available(iOS 27.3, visionOS 27.3, *)
enum ReplyReader {
    /// A few spoken sentences about the reply.
    static func summary(of reply: String) async throws -> String {
        let model = try availableModel()
        let text = SpokenText.from(markdown: reply)
        let instructions = Instructions(
            """
            You summarise a reply from Claude, an AI coding assistant, for someone who will \
            listen to it rather than read it. Write two to four short sentences of plain \
            spoken English. Keep what matters: what Claude did, what went wrong, what it \
            recommends, and anything it needs the person to decide or answer. No Markdown, no \
            lists, no code, and don't start with "The reply" or "Claude says".
            """)

        // A reply too long for the model is summarised a piece at a time, then the pieces'
        // summaries together.
        let budget = model.contextSize - (try await model.tokenCount(for: instructions)) - 700
        var pieces = try await split(text, toFit: budget, model: model)
        while pieces.count > 1 {
            var summaries: [String] = []
            for piece in pieces {
                let session = LanguageModelSession(model: model, instructions: instructions)
                summaries.append(try await session.respond(to: "Summarise this part of the reply:\n\n\(piece)").content)
            }
            pieces = try await split(summaries.joined(separator: "\n\n"), toFit: budget, model: model)
        }
        let session = LanguageModelSession(model: model, instructions: instructions)
        return try await session.respond(to: "Summarise this reply:\n\n\(pieces.first ?? text)").content
    }

    /// The parts of the reply about `topic`, read in full, or nil if none are.
    static func part(of reply: String, about topic: String) async throws -> String? {
        let sections = SpokenText.sections(of: reply)
        guard sections.count > 1 else {
            // One part only: the model just says whether it's about the topic.
            return try await choose(from: [reply], about: topic).isEmpty ? nil : SpokenText.from(markdown: reply)
        }
        let chosen = try await choose(from: sections.map(describe), about: topic)
        guard !chosen.isEmpty else { return nil }
        return sections.indices.filter(chosen.contains)
            .map { index in
                let section = sections[index]
                let body = SpokenText.from(markdown: section.markdown)
                return [section.heading.map { $0 + "." }, body].compactMap { $0 }.joined(separator: "\n")
            }
            .joined(separator: "\n\n")
    }

    @Generable
    struct Choice {
        @Guide(description: "The numbers of the parts about the topic, most relevant first. Empty if no part is about it.")
        var parts: [Int]
    }

    /// The indices of the parts about the topic.
    private static func choose(from parts: [String], about topic: String) async throws -> Set<Int> {
        let model = try availableModel()
        let instructions = Instructions(
            """
            You find which numbered parts of a reply from Claude, an AI coding assistant, are \
            about a topic someone asked about. A part is about the topic if it discusses it, \
            even in other words. Choose only parts that are.
            """)
        let budget = model.contextSize - (try await model.tokenCount(for: instructions)) - 300
        // Each part is shown shortened, so all of them fit together.
        var limit = 1200
        var prompt = ""
        while true {
            let listed = parts.enumerated().map { index, part in "[\(index + 1)] \(part.prefix(limit))" }
            prompt = "Topic: \(topic)\n\nParts:\n\n" + listed.joined(separator: "\n\n")
            limit /= 2
            if limit <= 60 { break }
            if try await model.tokenCount(for: prompt) <= budget { break }
        }
        let session = LanguageModelSession(model: model, instructions: instructions)
        let choice = try await session.respond(to: prompt, generating: Choice.self).content
        return Set(choice.parts.map { $0 - 1 }.filter(parts.indices.contains))
    }

    private static func describe(_ section: ReplySection) -> String {
        let body = SpokenText.from(markdown: section.markdown)
        return section.heading.map { "\($0): \(body)" } ?? body
    }

    /// Splits text at paragraph breaks into pieces of at most `budget` tokens. A paragraph too
    /// long by itself is cut at the nearest sentence.
    private static func split(_ text: String, toFit budget: Int, model: SystemLanguageModel) async throws -> [String] {
        if try await model.tokenCount(for: text) <= budget { return [text] }
        var pieces: [String] = []
        var current = ""
        for paragraph in text.components(separatedBy: "\n\n") {
            let candidate = current.isEmpty ? paragraph : current + "\n\n" + paragraph
            if try await model.tokenCount(for: candidate) <= budget {
                current = candidate
                continue
            }
            if !current.isEmpty { pieces.append(current) }
            current = paragraph
            // Roughly four characters a token: cut what's still too long.
            while try await model.tokenCount(for: current) > budget {
                let cut = current.index(current.startIndex, offsetBy: min(current.count, budget * 3))
                let head = current[..<cut]
                let end = head.lastIndex(of: ".").map { current.index(after: $0) } ?? cut
                pieces.append(String(current[..<end]))
                current = String(current[end...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    private static func availableModel() throws -> SystemLanguageModel {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            return model
        case .unavailable(.appleIntelligenceNotEnabled):
            throw SiriError.modelUnavailable("Turn on Apple Intelligence in Settings to summarise replies.")
        case .unavailable(.modelNotReady):
            throw SiriError.modelUnavailable("Apple Intelligence is still getting ready. Try again in a little while.")
        case .unavailable:
            throw SiriError.modelUnavailable("This device can't summarise replies.")
        }
    }
}
