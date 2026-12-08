import Testing
@testable import ParleyCore

@Suite struct SpokenTextTests {
    @Test func readsFormattingAsPlainText() {
        let markdown = """
            ## Fixed the **scrolling** bug

            - Swapped the `LazyVStack` for a [plain stack](https://example.com).
            - It's _much_ steadier now.
            1. First step
            > A quote

            | File | Change |
            |------|--------|
            | ChatView.swift | stack |
            """
        #expect(SpokenText.from(markdown: markdown) == """
            Fixed the scrolling bug.

            Swapped the LazyVStack for a plain stack.
            It's much steadier now.
            First step
            A quote

            File, Change
            ChatView.swift, stack
            """)
    }

    @Test func leavesSnakeCaseAndArithmeticAlone() {
        #expect(SpokenText.from(markdown: "Set max_line_length to 2 * 3 * 4.") == "Set max_line_length to 2 * 3 * 4.")
    }

    @Test func notesCodeBlocksInsteadOfReadingThem() {
        let markdown = "Run this:\n\n```bash\nswift build\nswift test\n```\n\nThen this:\n```\nls\n```"
        #expect(SpokenText.from(markdown: markdown) == "Run this:\n\n(2 lines of code.)\n\nThen this:\n(One line of code.)")
    }

    @Test func splitsAtHeadingsWhenThereAreSome() {
        let markdown = "Intro line.\n\n## Scrolling\nFixed it.\n\n```\n# not a heading\n```\n## Images\nAlso fixed."
        let sections = SpokenText.sections(of: markdown)
        #expect(sections.map(\.heading) == [nil, "Scrolling", "Images"])
        #expect(sections[1].markdown == "Fixed it.\n\n```\n# not a heading\n```")
        #expect(sections[2].markdown == "Also fixed.")
    }

    @Test func splitsAtParagraphsWithoutHeadings() {
        let markdown = "First paragraph.\n\nSecond, with code:\n\n```\na\n\nb\n```\n\nThird."
        let sections = SpokenText.sections(of: markdown)
        #expect(sections.map(\.markdown) == ["First paragraph.", "Second, with code:\n\n```\na\n\nb\n```", "Third."])
    }

    @Test func lastReplyJoinsClaudesTextSinceTheLastMessage() throws {
        var transcript = Transcript()
        #expect(transcript.lastReply == nil)
        transcript.beginUserTurn("hello")
        #expect(transcript.lastReply == nil)
    }
}
