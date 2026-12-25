internal import Color
internal import CustomDump
internal import Foundation
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct MarkdownTests {
    @Test(
        arguments: [
            ([40, 60], [100, 300], 1_000, [100, 300]), ([40, 60], [100, 300], 100, [40, 60]), ([40, 60], [100, 300], 20, [40, 60]), ([40, 60], [140, 260], 250, [90, 160]), ([50], [30], 10, [50])
        ] as [([CGFloat], [CGFloat], CGFloat, [CGFloat])]) func aColumnKeepsItsLongestWordAndSharesTheRoomLeft(least: [CGFloat], ideal: [CGFloat], room: CGFloat, widths: [CGFloat])
    { expectNoDifference(MarkdownTableLayout.widths(least: least, ideal: ideal, room: room), widths) }

    @Test(arguments: [
        ("a **b** [c](https://a.example)\n", ["**", "** [", "](https://a.example)"]), ("- [ ] a `b`\n", ["`", "`"]), ("---\n", []), ("[a]: https://a.example\n", []), ("| a | b |\n| - | - |\n", []),
        ("plain\n", []), ("> *a*", ["*", "*"])
    ]) func aMarkIsWhatNoTextCovers(source: String, marks: [String]) async {
        let rendering = await MarkdownSourceRendering.render(source, configuration: .standard).whole
        let line = String(source.prefix { character in character != "\n" })
        let found = MarkdownMarks.ranges(in: line, at: 0, runs: rendering.runs.filter { run in run.range.location < line.utf16.count })
        let covered = found.ranges.map { range in (source as NSString).substring(with: NSRange(range)) }
        expectNoDifference(covered.filter { mark in !mark.allSatisfy(\.isWhitespace) }, marks)
    }

    @Test(arguments: [
        "# One *two*\n\nthree **four** ~~five~~ `six`", "- a\n- b\n  - c", "3. a\n4. b", "- [x] a\n- [ ] b", "> a\n>\n> b", "```swift\nlet a = \"<b>\"\n```", "![a](https://a.example/b.png)\n\n---",
        "| a | b | c |\n| --- | --: | :-: |\n| 1 | 2 | 3 |", "[a **b**](https://a.example)\n\n- c"
    ]) func copiedMarkdownPastesBackAsItWasWritten(source: String) { expectNoDifference(HTMLNode.markdown(from: MarkdownNode.html(of: source)), source) }

    @MainActor
    @Test(arguments: [
        (RichTextCommand.bold, "one two", NSRange(4..<7), "one **two**", NSRange(6..<9)), (.bold, "one **two**", NSRange(6..<9), "one two", NSRange(4..<7)),
        (.bold, "one two", NSRange(5..<5), "one **two**", NSRange(7..<7)), (.bold, "one ", NSRange(4..<4), "one ****", NSRange(6..<6)),
        (.bold, "one two ", NSRange(3..<8), "one **two** ", NSRange(6..<9)), (.bold, "**one** two", NSRange(2..<11), "**one two**", NSRange(2..<9)),
        (.bold, "**`one`**", NSRange(3..<6), "`one`", NSRange(1..<4)), (.italic, "***one***", NSRange(3..<6), "**one**", NSRange(2..<5)), (.italic, "_one_", NSRange(1..<4), "one", NSRange(0..<3)),
        (.strikethrough, "- one\n- two", NSRange(0..<11), "- ~~one~~\n- ~~two~~", NSRange(4..<17)), (.inlineCode, "one", NSRange(0..<3), "`one`", NSRange(1..<4)),
        (.bold, "## one", NSRange(0..<6), "## **one**", NSRange(5..<8)), (.bold, "- [ ] one", NSRange(0..<9), "- [ ] **one**", NSRange(8..<11)),
        (.underline, "one", NSRange(0..<3), "one", NSRange(0..<3))
    ]) func aCommandTurnsItsMarksOnAndOff(command: RichTextCommand, source: String, selection: NSRange, expected: String, kept: NSRange) {
        let session = EditorSession(document: EditorDocument(source))
        session.select([selection])
        MarkdownFormatting().apply(command, to: session, configuration: .standard)
        expectNoDifference(session.document.text, expected)
        expectNoDifference(session.selectedRanges, [kept])
        session.document.undoManager.undo()
        expectNoDifference(session.document.text, source)
    }

    @MainActor
    @Test(
        arguments: [
            ("**one two**", [NSRange(2..<5), NSRange(6..<9)], "one two", [NSRange(0..<7)]),
            ("**one two** three", [NSRange(2..<5), NSRange(6..<9), NSRange(12..<17)], "**one two** **three**", [NSRange(2..<9), NSRange(14..<19)])
        ] as [(String, [NSRange], String, [NSRange])]) func selectionsUnderOneMarkChangeItOnce(source: String, selections: [NSRange], expected: String, kept: [NSRange])
    {
        let session = EditorSession(document: EditorDocument(source))
        session.select(selections)
        MarkdownFormatting().apply(.bold, to: session, configuration: .standard)
        expectNoDifference(session.document.text, expected)
        expectNoDifference(session.selectedRanges, kept)
    }

    @Test func aPictureStandsBetweenTheTextAroundIt() {
        let nodes = MarkdownNode.parse("a ![b](https://a.example/b.png) c", baseURL: nil)
        expectNoDifference(nodes.first?.children.map(\.picture), [nil, URL(string: "https://a.example/b.png"), nil])
        expectNoDifference(nodes.first?.children.map { part in String(part.text.characters) }, ["a ", "b", " c"])
        expectNoDifference(MarkdownNode.parse("a", baseURL: nil).first?.children.count, 0)
    }

    @Test func quotesNestedWithoutLimitEndInTheirText() {
        let quotes = MarkdownNode.parse(String(repeating: ">", count: 200) + " a", baseURL: nil, depthLimit: 8)
        let levels = Array(sequence(first: quotes) { nodes in nodes.first.flatMap { node in node.children.isEmpty ? nil : node.children } })
        expectNoDifference(levels.count, 8)
        expectNoDifference(levels.last?.first.map { node in String(node.text.characters) }, "a")
    }

    @Test func readsTheRolesOfALanguageItKnowsAlone() async {
        let code = "\u{1F600} // note\nlet a = \"b\""
        let spans = await CodeHighlighter.standard.language("swift").render(code)?.renderingSpans ?? []
        let roles = spans.map { span in "\(span.role) \((code as NSString).substring(with: span.range))" }
        #expect(roles.contains("comment // note") && roles.contains("keyword let"), "\(roles)")
        let unknown = await CodeHighlighter.standard.highlight("no such language", code)?.renderingSpans
        expectNoDifference(unknown, [])
        let unlabeled = await CodeHighlighter.standard.highlight(nil, code)
        expectNoDifference(unlabeled, nil)
    }

    @Test func solvesInkForTheCanvasAThemeStates() {
        let canvas = PerceptualColor(oklch: .init(lightness: 0.2, chroma: 0, hue: 0))
        let theme = SyntaxTheme(traits: [.comment: .emphasized], canvas: AdaptiveColor(uniform: canvas)).resolved(palette: .default, colorScheme: .light, contrast: .standard)
        expectNoDifference(theme.canvas, canvas)
        expectNoDifference(theme.traits, [.comment: .emphasized])
        SyntaxRole.allCases.forEach { role in #expect(theme[role].oklch.lightness > 0.5, "\(role)") }
    }
}
