internal import Algorithms
internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import Observation
internal import PropertyBased
internal import SwiftUI
internal import Synchronization
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct EditorsTests {
    @MainActor private func withEditor(_ text: String, find: Binding<FindQuery>? = nil, _ body: (EditorTextController, EditorSession) -> Void) throws {
        func viewport(in root: NSView) -> EditorViewport? { root as? EditorViewport ?? root.subviews.firstNonNil { viewport(in: $0) } }

        let session = EditorSession(document: EditorDocument(text))
        let editor = EditorHost(title: "Source", session: session, presentation: session.presentation, mode: .code(nil), configuration: .init()).environment(
            \.editorBehavior.find, find.map { query in (query, nil) })
        let host = Offscreen().host(editor, size: CGSize(width: 320, height: 160))
        let controller = try #require(viewport(in: host)?.textView.delegate as? EditorTextController)
        withExtendedLifetime(host) { body(controller, session) }
    }

    // --- [MARKDOWN]

    @Test(arguments: [
        "one **two**\n\n# three\n\n- a\n\n  *b*\n- c\n\nafter `d`\n", "```swift\nlet a = 1\n\n**b**\n```\n\n*c*\n", "~~~\n**open**\n\n*d*", "<!-- **a**\n\n*b* -->\n\n**c**\n",
        "[a] and [B  c] and **d**\n\n[a]: https://a.example\n[b c]: <https://b.example> \"title\"\n\n1. *e*\n\n10. **f**\n", "\n\n    code\n\n    more\n\n> *quote*\n\n***\n\n**end**"
    ]) func markdownParsedByBlockIsStyledAsTheWholeText(_ source: String) async {
        let configuration = MarkdownEditingConfiguration.standard
        let whole = configuration.parse(source).sourceRuns(in: source)
        let rendering = await MarkdownSourceRendering.render(source, configuration: configuration).whole
        expectNoDifference(rendering.runs.map(\.range), whole.map(\.range))
        expectNoDifference(rendering.runs.map(\.target?.url), whole.map(\.run.link))
    }

    @Test func aKeyParsesTheParagraphItIsTypedInAlone() async {
        let styled = Mutex(0)
        let configuration = MarkdownEditingConfiguration(role: { _ in
            styled.withLock { count in count += 1 }
            return nil
        })
        let source = (0..<100).map { index in "paragraph \(index)" }.joined(separator: "\n\n")
        let (_, blocks) = await MarkdownSourceRendering.render(source, configuration: configuration)
        styled.withLock { count in count = 0 }
        let (whole, _) = await MarkdownSourceRendering.render(source.replacing("paragraph 50", with: "paragraph 50x"), configuration: configuration, reusing: blocks)
        expectNoDifference(styled.withLock(\.self), 1)
        expectNoDifference(whole.runs.count, 100)
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func streamedMarkdownPublishesTheLatestTextOfEachBurst() async {
        let rendering = MarkdownRendering()
        defer { rendering.detach() }
        @MainActor func publish(_ title: String) async {
            let request = MarkdownRendering.Request(source: "# " + title, baseURL: nil)
            title.indices.forEach { end in rendering.show(.init(source: "# \(title[..<end])", baseURL: nil)) }
            rendering.show(request)
            let published = await Observations { rendering.shown?.request }.contains(request)
            #expect(published)
            expectNoDifference(rendering.sections?.flatMap(\.nodes).map(\.plainText), [title])
        }
        await publish("First")
        await publish("First draft")
    }

    @Test(arguments: ["# a\n\nb [c]\n\n- d\n\n- e\n\n[c]: https://c.example\n\nf", "```\na\n\nb\n```\n\nc\n\n> d\n\n| a | b |\n| - | -: |\n| 1 | 2 |\n"])
    func markdownReadInPiecesGivesTheSectionsOfTheWhole(_ source: String) async {
        let known = await source.indices.async.reduce([MarkdownBlock: [MarkdownNode]]()) { known, end in await MarkdownSection.sections(of: String(source[..<end]), baseURL: nil, reusing: known).blocks
        }
        let (streamed, _) = await MarkdownSection.sections(of: source, baseURL: nil, reusing: known)
        let (whole, _) = await MarkdownSection.sections(of: source, baseURL: nil, reusing: [:])
        expectNoDifference(streamed.map(\.offset), whole.map(\.offset))
        let (pieces, complete) = (streamed.flatMap(\.nodes), whole.flatMap(\.nodes))
        expectNoDifference(pieces.map(\.text), complete.map(\.text))
        expectNoDifference(pieces.flatMap(\.children).map(\.kind), complete.flatMap(\.children).map(\.kind))
    }

    @Test func aTaskNamesTheCharacterBetweenItsBrackets() async {
        let source = "🚀\n\n- [ ] open\n- [x] done\n"
        let (sections, _) = await MarkdownSection.sections(of: source, baseURL: nil, reusing: [:])
        let boxes = sections.flatMap { section in section.nodes.flatMap(\.children).compactMap { item in item.task?.box.map { box in NSRange(location: section.offset + box, length: 1) } } }
        expectNoDifference(boxes.map { box in (source as NSString).substring(with: box) }, [" ", "x"])
    }

    @Test func emphasisOnAWrappedLineIsStyledWhereItStands() {
        let source = "> one\nlazy **bold**"
        let runs = MarkdownEditingConfiguration.standard.parse(source).sourceRuns(in: source)
        let bold = runs.filter { entry in entry.run.inlinePresentationIntent == .stronglyEmphasized }.map { entry in (source as NSString).substring(with: entry.range) }
        expectNoDifference(bold, ["bold"])
    }

    @Test(arguments: [("- a", "- "), ("9. nine", "10. "), ("  - [x] done", "  - [ ] "), ("> > q", "> > "), ("---", nil), ("-dash", nil)]) func returnContinuesAListOrQuote(
        _ line: String, _ expected: String?
    ) { expectNoDifference(MarkdownLineOpening(line[...])?.next, expected) }

    // --- [HIGHLIGHTING]

    @MainActor @Test(.timeLimit(.minutes(1))) func aHighlightAskedForBeforeAnEditorWasParkedNeverShowsAfterItReturns() async {
        let calls = Mutex(0)
        let (begun, begin) = AsyncStream<Void>.makeStream()
        let (held, release) = AsyncStream<Void>.makeStream()
        let (changed, change) = AsyncStream<Void>.makeStream()
        let provider = CodeHighlighter { _, code in
            let call = calls.withLock { count -> Int in
                count += 1
                return count
            }
            begin.yield()
            _ = call == 1 ? await held.first { @Sendable _ in true } : nil
            return CodeSyntaxSnapshot(source: code, spans: [CodeSyntaxSpan(range: NSRange(0..<call), role: .keyword)])
        }
        let (highlighting, document) = (EditorHighlighting(), EditorDocument("let value"))
        defer { highlighting.detach() }
        var shown: [[NSRange]] = []
        highlighting.onChange = {
            shown.append(highlighting.spans.map(\.range))
            change.yield()
        }
        highlighting.update(for: document, mode: .code(provider), isParked: false)
        _ = await begun.first { @Sendable _ in true }
        highlighting.update(for: document, mode: .code(nil), isParked: true)
        highlighting.update(for: document, mode: .code(provider), isParked: false)
        release.yield()
        _ = await changed.first { @Sendable _ in true }
        expectNoDifference(shown, [[NSRange(0..<2)]])
    }

    @Test(arguments: [(4, "x", NSRange(2..<8)), (7, "x", NSRange(2..<8)), (0, "x", NSRange(3..<8)), (9, "x", NSRange(2..<7)), (4, "\n", nil), (0, "\n", NSRange(3..<8))])
    func aStyleFollowsTheTextTypedIntoIt(_ location: Int, _ text: String, _ expected: NSRange?) {
        let edit = EditorSourceEdit([.init(range: NSRange(location: location, length: 0), text: text)])
        expectNoDifference(edit.following(NSRange(2..<7), documentLength: 11), expected)
    }

    @Test(
        arguments: [
            ([(0..<12, .comment), (4..<5, .variable)], [(0..<4, .comment), (4..<5, .variable), (5..<12, .comment)]), ([(0..<3, .keyword), (0..<3, .type)], [(0..<3, .type)]),
            ([(0..<3, .keyword), (3..<6, .keyword)], [(0..<6, .keyword)]),
            ([(0..<8, .comment), (1..<5, .string), (2..<3, .number), (4..<6, .type)], [(0..<1, .comment), (1..<2, .string), (2..<3, .number), (3..<4, .string), (4..<6, .type), (6..<8, .comment)])
        ] as [([(Range<Int>, SyntaxRole)], [(Range<Int>, SyntaxRole)])]) func textTakesTheRoleOfTheLastSpanToStartOnIt(_ spans: [(Range<Int>, SyntaxRole)], _ expected: [(Range<Int>, SyntaxRole)])
    {
        let (given, drawn) = (spans.map { first, second in CodeSyntaxSpan(range: NSRange(first), role: second) }, expected.map { first, second in CodeSyntaxSpan(range: NSRange(first), role: second) })
        expectNoDifference(CodeSyntaxSnapshot(source: "let x = \"🚀\"", spans: given).renderingSpans, drawn)
    }

    @Test(arguments: [(9..<11, true), (9..<10, false), (-1..<1, false), (11..<13, false), (5..<5, false)]) func aSpanThatSplitsACharacterOrLeavesTheTextIsDropped(_ range: Range<Int>, _ isDrawn: Bool)
    {
        let span = CodeSyntaxSpan(range: NSRange(range), role: .string)
        expectNoDifference(CodeSyntaxSnapshot(source: "let x = \"🚀\"", spans: [span]).renderingSpans, isDrawn ? [span] : [])
    }

    // --- [LINE_INDEX]

    @Test func anEditedLineIndexEqualsAFreshOne() async {
        let pieces = ["a", "\n", "\r", "\r\n", "🚀"]
        await propertyCheck(
            input: Gen.int(in: pieces.indices).array(of: 0...40), Gen.int(in: 0..<100_000).array(of: 1...12), Gen.int(in: pieces.indices).array(of: 0...6),
            perform: { start, places, typed in
                let text = start.map { piece in pieces[piece] }.joined()
                let insertion = typed.map { piece in pieces[piece] }.joined()
                _ = places.reduce((text: text, index: CodeLineIndex(text: text))) { state, place in
                    let length = state.text.utf16.count
                    let location = place % (length + 1)
                    let edit = EditorSourceEdit([.init(range: NSRange(location: location, length: min(place / 1_000 % 4, length - location)), text: insertion)])
                    let next = edit.applying(to: state.text)
                    let index = state.index.applying(edit, to: next as NSString)
                    #expect(index == CodeLineIndex(text: next))
                    return (next, index)
                }
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func everyOffsetStandsInTheLineTheLastBreakBeforeItBegins() async {
        await propertyCheck(
            input: Gen.element(of: ["a", "\n", "\r", "\r\n", "🚀"]).array(of: 0...200).map { pieces in pieces.compactMap(\.self).joined() },
            perform: { text in
                let starts = [0] + text.indices.filter { text[$0].isNewline }.map { text.index(after: $0).utf16Offset(in: text) }
                let offsets = Array(0...text.utf16.count)
                let positions = offsets.map { offset in
                    let line = starts.count { start in start <= offset } - 1
                    return CodeLinePosition(line: line, column: offset - starts[line])
                }
                let index = CodeLineIndex(text: text)
                expectNoDifference(offsets.map(index.position(atUTF16Offset:)), positions)
                expectNoDifference(positions.map(index.utf16Offset(at:)), offsets)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test(arguments: [("a\nb", -5, 0, 0), ("a\nb", 99, 1, 1), ("a\n", 99, 1, 0), ("", 99, 0, 0)]) func anOffsetOutsideTheTextIsTheNearestOneInside(
        _ text: String, _ offset: Int, _ line: Int, _ column: Int
    ) { expectNoDifference(CodeLineIndex(text: text).position(atUTF16Offset: offset), CodeLinePosition(line: line, column: column)) }

    // --- [EDITING]

    @MainActor @Test func textTypedAfterAWritingToolsPanelThatReportsNoEndReachesTheDocument() throws {
        try withEditor("one") { controller, session in
            let view = controller.scrollView.textView
            controller.textViewWritingToolsWillBegin(view)
            view.insertText("two ", replacementRange: NSRange(0..<0))
            expectNoDifference(session.document.text, "two one")
            #expect(!session.document.hasActiveInput)
        }
    }

    @MainActor @Test func undoTakesBackARunOfTypingAndThenTheLineBeforeIt() {
        let document = EditorDocument("")
        let session = EditorSession(document: document)
        "one\ntwo".forEach { character in
            let edit = EditorSourceEdit([.init(range: NSRange(location: document.text.utf16.count, length: 0), text: String(character))])
            let change = document.change(edit)
            let end = NSRange(location: change.text.utf16.count, length: 0)
            document.commit(change, at: document.version, selecting: .init(selections: [.init(ranges: [end])]), in: session)
        }
        document.undoManager.undo()
        expectNoDifference(document.text, "one\n")
        expectNoDifference(session.selectedRanges, [NSRange(4..<4)])
        document.undoManager.undo()
        expectNoDifference(document.text, "")
        document.undoManager.redo()
        expectNoDifference(document.text, "one\n")
    }

    @MainActor @Test(arguments: [("if a {\n    b", "    if a {\n        b"), ("if a {\n\tb", "\tif a {\n\t\tb")]) func indentingKeepsTheStyleOfTheFileAndIsTakenBackByOutdenting(
        _ source: String, _ expected: String
    ) {
        let session = EditorSession(document: EditorDocument(source))
        session.select([NSRange(0..<source.utf16.count)])
        session.perform(.indentLines)
        expectNoDifference(session.document.text, expected)
        session.perform(.outdentLines)
        expectNoDifference(session.document.text, source)
    }

    @Test(
        arguments: [
            (.spaces(4), "  let a = 1", "\n  "), (.spaces(4), "\tlet a", "\n\t"), (.spaces(4), "a", "\n"), (.spaces(2), "  if a { ", "\n    "), (.tabs, "\tcall(", "\n\t\t"),
            (.automatic, "   a [", "\n      "), (.spaces(2), "  {}", "\n  ")
        ] as [(Indentation, String, String)]) func aNewLineKeepsIndentationAndDeepensAfterAnOpenBracket(_ indentation: Indentation, _ line: String, _ expected: String)
    { expectNoDifference(indentation.newline(after: line, in: line), expected) }

    @MainActor @Test func aProblemMovesWithTheTextBeforeItAndTheNextOneIsSelected() {
        let document = EditorDocument("let a\nlet b")
        let session = EditorSession(document: document)
        document.diagnostics = [CodeDiagnostic(range: NSRange(4..<5), severity: .warning, message: "a"), CodeDiagnostic(range: NSRange(10..<11), severity: .error, message: "b")]
        session.select([NSRange(0..<0)])
        session.perform(.indentLines, indentation: .spaces(2))
        expectNoDifference(document.diagnostics.map(\.range), [NSRange(6..<7), NSRange(12..<13)])
        session.perform(.nextProblem)
        session.perform(.nextProblem)
        expectNoDifference(session.selectedRanges, [NSRange(12..<13)])
        session.perform(.nextProblem)
        expectNoDifference(session.selectedRanges, [NSRange(6..<7)])
    }

    @Test(arguments: [(nil, true, "", 0), (0, true, "", 4), (4, false, "", 0), (4, true, "", nil), (nil, false, "", 4), (nil, true, "tw", 4)] as [(Int?, Bool, String, Int?)])
    func aRotorStepsThroughLandmarksInBothDirections(_ location: Int?, _ forward: Bool, _ filter: String, _ expected: Int?) {
        let landmarks = [EditorLandmark(range: NSRange(0..<3), label: "one"), EditorLandmark(range: NSRange(4..<7), label: "two")]
        let found = landmarks.next(after: location, forward: forward, naming: filter) { landmark in landmark.label ?? "" }
        expectNoDifference(found?.range.location, expected)
    }

    @MainActor @Test func aPlaceToShowOpensItsFoldAndIsShownOnce() {
        let session = EditorSession(document: EditorDocument("a {\nb\nc\n}\nd"))
        session.select([NSRange(0..<8)])
        session.perform(.toggleFold)
        expectNoDifference(session.folds, [4..<8])
        session.select([NSRange(6..<7)])
        expectNoDifference(session.folds, [4..<8])
        session.scroll(to: .selection)
        expectNoDifference(session.folds, [])
        expectNoDifference([session.takeScroll()?.target, session.takeScroll()?.target], [.selection, nil])
    }

    @MainActor @Test func anEditOfAnotherPaneDuringACompositionLeavesBothWithOneText() throws {
        try withEditor("one") { controller, session in
            let (view, document) = (controller.scrollView.textView, session.document)
            view.setMarkedText("x", selectedRange: NSRange(1..<1), replacementRange: NSRange(3..<3))
            let edit = EditorSourceEdit([.init(range: NSRange(0..<0), text: "two ")])
            document.commit(document.change(edit), at: document.version, selecting: .init(), in: EditorSession(document: document))
            view.unmarkText()
            expectNoDifference(document.text, "two one")
            expectNoDifference(view.string, "two one")
        }
    }

    @MainActor @Test func textTypedAtTwoCaretsIsTakenBackInOneStep() throws {
        try withEditor("a\nb") { controller, session in
            let view = controller.scrollView.textView
            view.install([1, 3].map { place in EditorSession.Selection(ranges: [NSRange(location: place, length: 0)]) })
            view.insertText("!", replacementRange: NSRange(location: NSNotFound, length: 0))
            expectNoDifference(session.document.text, "a!\nb!")
            expectNoDifference(session.selectedRanges, [NSRange(2..<2), NSRange(5..<5)])
            session.document.undoManager.undo()
            expectNoDifference(session.document.text, "a\nb")
        }
    }

    @MainActor @Test func completingAWordAfterATriggerReplacesTheTriggerToo() throws {
        try withEditor("to @ma") { controller, _ in
            let view = controller.scrollView.textView
            view.completionTriggers = ["@"]
            view.setSelectedRange(NSRange(6..<6))
            expectNoDifference(view.rangeForUserCompletion, NSRange(3..<6))
        }
    }

    @MainActor @Test func spellingAPersonTurnsOffStaysOffWhenTheEditorUpdates() {
        let view = EditorTextView(frame: .zero)
        view.assist(.prose)
        view.toggleContinuousSpellChecking(nil)
        view.assist(.prose)
        #expect(!view.isContinuousSpellCheckingEnabled)
    }

    @MainActor @Test func editingCommandsWaitForCompositionInAnotherPane() {
        let document = EditorDocument("first\nsecond")
        let composing = EditorSession(document: document)
        composing.select([NSRange(6..<12)])
        let editing = EditorSession(document: document)
        composing.hasActiveInput = true
        editing.perform(.indentLines)
        expectNoDifference(document.text, "first\nsecond")
        #expect(!document.undoManager.canUndo)
        composing.hasActiveInput = false
        editing.perform(.indentLines)
        expectNoDifference(document.text, "\tfirst\nsecond")
        expectNoDifference(composing.selectedRanges, [NSRange(7..<13)])
        document.undoManager.undo()
        expectNoDifference(document.text, "first\nsecond")
        expectNoDifference(composing.selectedRanges, [NSRange(6..<12)])
    }

    // --- [SEARCH]

    @MainActor @Test func findNextInTheEditMenuStepsThroughMatches() throws {
        @Binding(storing: FindQuery(pattern: "a")) var query: FindQuery
        query.search("a b a")
        query.step(by: 1)
        let next = NSMenuItem(title: "", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "")
        next.tag = NSTextFinder.Action.nextMatch.rawValue
        try withEditor("a b a", find: $query) { controller, _ in
            let view = controller.scrollView.textView
            view.performTextFinderAction(next)
            #expect(view.validateUserInterfaceItem(next))
        }
        expectNoDifference(query.activeIndex, 1)
    }

    @Test(
        arguments: [
            ("foo", [], "Foo foo foobar foo", [0, 4, 8, 15]), ("foo", [.caseSensitive], "Foo foo foobar foo", [4, 8, 15]), ("foo", [.wholeWord], "Foo foo foobar foo", [0, 4, 15]),
            ("C++", [.wholeWord], "C++ C+++ xC++", [0]), ("fo+", [], "fo+ foo", [0]), ("fo+", [.regularExpression, .wholeWord], "fo foob foo", [0, 8])
        ] as [(String, Set<FindOption>, String, [Int])]) func theOptionsDecideWhatMatches(_ pattern: String, _ options: Set<FindOption>, _ text: String, _ locations: [Int])
    {
        var query = FindQuery(pattern: pattern, options: options)
        query.search(text)
        expectNoDifference(query.matches.map(\.location), locations)
    }

    @Test(arguments: [([], false, 1), ([.regularExpression], true, 0)] as [(Set<FindOption>, Bool, Int)]) func anUnreadableExpressionIsAnErrorAndNotAnEmptyResult(
        _ options: Set<FindOption>, _ isRefused: Bool, _ count: Int
    ) {
        var query = FindQuery(pattern: "[a", options: options)
        query.search("[a")
        expectNoDifference(query.patternError?.is(\.invalidPattern) ?? false, isRefused)
        expectNoDifference(query.matches.count, count)
    }

    @Test(arguments: [([.wrapAround], [2, 0, 2]), ([], [2, 2, 1])] as [(Set<FindOption>, [Int?])]) func steppingPastAnEndWrapsOnlyWhereAsked(_ options: Set<FindOption>, _ expected: [Int?]) {
        var query = FindQuery(pattern: "a", options: options)
        query.search("a a a")
        let active = [-1, 1, -1].map { offset in
            query.step(by: offset)
            return query.activeIndex
        }
        expectNoDifference(active, expected)
    }

    @Test func replacingAllFillsEachMatchWithItsOwnGroupsAndReadsNoInsertedText() {
        var text = "v1 v23"
        var query = FindQuery(pattern: "(\\d+)", replacement: "$1$1", options: [.regularExpression])
        let replaced = query.replace(in: &text, scope: .all)
        expectNoDifference(text, "v11 v2323")
        expectNoDifference(replaced.count, 2)
    }

    @Test func selectionOnlyReplacementCannotReuseWholeDocumentMatches() {
        var source = "foo foo"
        var query = FindQuery(pattern: "foo", replacement: "bar")
        query.search(source)
        query.options.insert(.inSelection)
        #expect(query.matches.isEmpty)
        let absent = query.replace(in: &source, scope: .all)
        expectNoDifference(absent.count, 0)
        query.search(source, in: [NSRange(4..<7)])
        let scoped = query.replace(in: &source, scope: .all)
        expectNoDifference(scoped.count, 1)
        expectNoDifference(source, "foo bar")
        query.options.remove(.inSelection)
        let remaining = query.replace(in: &source, scope: .all)
        expectNoDifference(remaining.count, 1)
        expectNoDifference(source, "bar bar")
    }

    @Test(arguments: [Set<FindOption>(), [.inSelection]]) func changingAMatchOptionKeepsReplacementInsideTheSearchedRanges(_ options: Set<FindOption>) {
        var text = "foo foo Foo"
        var query = FindQuery(pattern: "foo", replacement: "bar", options: options)
        query.search(text, in: [NSRange(4..<11)])
        query.options.insert(.caseSensitive)
        let edits = query.replace(in: &text, scope: .all)
        expectNoDifference(edits.count, 1)
        expectNoDifference(text, "foo bar Foo")
        text = "extra foo foo Foo"
        query.pattern = "Foo"
        let stale = query.replace(in: &text, scope: .all)
        expectNoDifference(stale.count, 0)
        expectNoDifference(text, "extra foo foo Foo")
    }
}
