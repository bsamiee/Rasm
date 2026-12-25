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
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor private final class HeldQuery { var query = FindQuery(pattern: "a") }

struct EditorsTests {
    @MainActor private func mounted(
        _ text: String, mode: EditorHost.Mode = .code(nil), configuration: CodeEditorConfiguration = .init(), find: Binding<FindQuery>? = nil
    ) -> (controller: EditorTextController, session: EditorSession) {
        let session = EditorSession(document: EditorDocument(text))
        let controller = EditorTextController()
        controller.sync(EditorHost(title: "Source", session: session, presentation: session.presentation, mode: mode, configuration: configuration, findQuery: find))
        return (controller, session)
    }

    @MainActor @Test func textTypedAfterAWritingToolsPanelThatReportsNoEndReachesTheDocument() {
        let (controller, session) = mounted("one")
        let view = controller.scrollView.textView
        withExtendedLifetime(controller) {
            controller.textViewWritingToolsWillBegin(view)
            view.insertText("two ", replacementRange: NSRange(0..<0))
        }
        expectNoDifference(session.document.text, "two one")
        #expect(!session.document.hasActiveInput)
    }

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
        expectNoDifference(styled.withLock { count in count }, 1)
        expectNoDifference(whole.runs.count, 100)
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func streamedMarkdownShowsWhileTextKeepsArriving() async {
        let rendering = MarkdownRendering()
        let stream = Task {
            await (1...).async.prefix { _ in !Task.isCancelled }.forEach { pieces in
                rendering.show(.init(source: String(repeating: "word ", count: pieces % 2_000), baseURL: nil))
                await Task.yield()
            }
        }
        let isShown = await Observations { rendering.sections != nil }.contains(true)
        stream.cancel()
        #expect(isShown)
    }

    @Test(arguments: ["# a\n\nb [c]\n\n- d\n\n- e\n\n[c]: https://c.example\n\nf", "```\na\n\nb\n```\n\nc\n\n> d\n\n| a | b |\n| - | -: |\n| 1 | 2 |\n"])
    func markdownReadInPiecesGivesTheSectionsOfTheWhole(_ source: String) async {
        let known = await source.indices.async.reduce(into: [MarkdownBlock: [MarkdownNode]]()) { known, end in
            known = await MarkdownSection.sections(of: String(source[..<end]), baseURL: nil, reusing: known).blocks
        }
        let (streamed, _) = await MarkdownSection.sections(of: source, baseURL: nil, reusing: known)
        let (whole, _) = await MarkdownSection.sections(of: source, baseURL: nil, reusing: [:])
        expectNoDifference(streamed.map(\.offset), whole.map(\.offset))
        expectNoDifference(streamed.flatMap(\.nodes).map(\.text), whole.flatMap(\.nodes).map(\.text))
        expectNoDifference(streamed.flatMap(\.nodes).flatMap(\.children).map(\.kind), whole.flatMap(\.nodes).flatMap(\.children).map(\.kind))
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

    @Test(arguments: [(4, "x", NSRange(2..<8)), (7, "x", NSRange(2..<8)), (0, "x", NSRange(3..<8)), (9, "x", NSRange(2..<7)), (4, "\n", nil), (0, "\n", NSRange(3..<8))])
    func aStyleFollowsTheTextTypedIntoIt(_ location: Int, _ text: String, _ expected: NSRange?) {
        let edit = EditorSourceEdit([.init(range: NSRange(location: location, length: 0), text: text)])
        expectNoDifference(edit.following(NSRange(2..<7), documentLength: 11), expected)
    }

    @MainActor @Test func findNextInTheEditMenuStepsThroughMatches() {
        let held = HeldQuery()
        held.query.search("a b a")
        held.query.step(by: 1)
        let controller = mounted("a b a", find: Binding(get: { held.query }, set: { query in held.query = query })).controller
        let next = NSMenuItem(title: "", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "")
        next.tag = NSTextFinder.Action.nextMatch.rawValue
        let isEnabled = withExtendedLifetime(controller) {
            let view = controller.scrollView.textView
            view.performTextFinderAction(next)
            return view.validateUserInterfaceItem(next)
        }
        #expect(isEnabled)
        expectNoDifference(held.query.activeIndex, 1)
    }

    @MainActor @Test func undoTakesBackARunOfTypingAndThenTheLineBeforeIt() {
        let document = EditorDocument("")
        let session = EditorSession(document: document)
        "one\ntwo".forEach { character in
            let edit = EditorSourceEdit([.init(range: NSRange(location: document.text.utf16.count, length: 0), text: String(character))])
            let text = edit.applying(to: document.text)
            document.commit(text, edit: edit, selection: .init(selections: [NSRange(location: text.utf16.count, length: 0)]), in: session, at: document.version)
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

    @Test(arguments: [("  let a = 1", "\n  "), ("  if a { ", "\n    "), ("\tcall(", "\n\t  "), ("a", "\n")]) func returnKeepsTheIndentOfItsLineAndDeepensItAfterABracket(
        _ line: String, _ expected: String
    ) { expectNoDifference(Indentation.spaces(2).newline(after: line, in: line), expected) }

    @Test(arguments: [("- a", "- "), ("9. nine", "10. "), ("  - [x] done", "  - [ ] "), ("> > q", "> > "), ("---", nil), ("-dash", nil)]) func returnContinuesAListOrQuote(
        _ line: String, _ expected: String?
    ) { expectNoDifference(MarkdownLineOpening(line[...])?.next, expected) }

    @Test func anEditedLineIndexEqualsAFreshOne() async {
        let pieces = ["a", "\n", "\r", "\r\n", "🚀"]
        await propertyCheck(input: Gen.int(in: 0..<5).array(of: 0...40), Gen.int(in: 0..<100_000).array(of: 1...12), Gen.int(in: 0..<5).array(of: 0...6)) { start, places, typed in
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
        }
    }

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

    @Test(arguments: [(nil, true, "", 0), (0, true, "", 4), (4, false, "", 0), (4, true, "", nil), (nil, false, "", 4), (nil, true, "tw", 4)]) func aRotorStepsThroughLandmarksInBothDirections(
        _ location: Int?, _ forward: Bool, _ filter: String, _ expected: Int?
    ) {
        let landmarks = [EditorLandmark(range: NSRange(0..<3), label: "one"), EditorLandmark(range: NSRange(4..<7), label: "two")]
        let found = landmarks.next(after: location, forward: forward, naming: filter) { landmark in landmark.label ?? "" }
        expectNoDifference(found?.range.location, expected)
    }

    @MainActor @Test func completingAWordAfterATriggerReplacesTheTriggerToo() {
        let view = mounted("to @ma").controller.scrollView.textView
        view.completionTriggers = ["@"]
        view.setSelectedRange(NSRange(6..<6))
        expectNoDifference(view.rangeForUserCompletion, NSRange(3..<6))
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

    @Test func findQuerySearchesStepsAndReplacesDeterministically() {
        let text = "Foo foo foobar foo"
        var wholeWord = FindQuery(pattern: "foo", options: [.wholeWord, .wrapAround])
        wholeWord.search(text)
        expectNoDifference(wholeWord.patternError == nil, true)
        expectNoDifference(wholeWord.matches.count, 3)

        var caseSensitive = FindQuery(pattern: "Foo", options: [.caseSensitive])
        caseSensitive.search(text)
        expectNoDifference(caseSensitive.matches.count, 1)

        var invalidRegex = FindQuery(pattern: "[unterminated", options: [.regularExpression])
        invalidRegex.search(text)
        #expect(invalidRegex.patternError?.is(\.invalidPattern) == true)
        #expect(invalidRegex.matches.isEmpty)

        wholeWord.step(by: -1)
        expectNoDifference(wholeWord.activeIndex, 2)
        wholeWord.step(by: 1)
        expectNoDifference(wholeWord.activeIndex, 0)
        wholeWord.step(by: -1)
        expectNoDifference(wholeWord.activeIndex, 2)

        var clamped = FindQuery(pattern: "foo", options: [.wholeWord])
        clamped.search(text)
        clamped.step(by: -1)
        clamped.step(by: 1)
        expectNoDifference(clamped.activeIndex, 2)

        var replacement = FindQuery(pattern: "v(\\d+)", replacement: "r$1", options: [.regularExpression])
        var versions = "v1 v23"
        let replaced = replacement.replace(in: &versions, scope: .all)
        expectNoDifference(versions, "r1 r23")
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

    @Test func codeLineIndexHandlesEmptyCRLFAndSurrogatePairs() {
        let empty = CodeLineIndex()
        expectNoDifference(empty.lineCount, 1)
        expectNoDifference(empty.lineRange(forLine: 0), NSRange(location: 0, length: 0))
        expectNoDifference(empty.position(atUTF16Offset: 0), CodeLinePosition(line: 0, column: 0))

        let text = "let a = \"🚀\"\r\nlet b = 2\n"
        let index = CodeLineIndex(text: text)
        expectNoDifference(index.lineCount, 3)
        expectNoDifference(
            (0..<index.lineCount).map { line in index.lineRange(forLine: line) }, [NSRange(location: 0, length: 14), NSRange(location: 14, length: 10), NSRange(location: 24, length: 0)])
        expectNoDifference(index.lineIndex(atUTF16Offset: -5), 0)
        expectNoDifference(index.lineIndex(atUTF16Offset: 13), 0)
        expectNoDifference(index.lineIndex(atUTF16Offset: 14), 1)
        expectNoDifference(index.lineIndex(atUTF16Offset: 999), 2)

        let pos = index.position(atUTF16Offset: 18)
        expectNoDifference(pos, CodeLinePosition(line: 1, column: 4))
        expectNoDifference(index.utf16Offset(at: pos), 18)
    }

    @Test func codeSyntaxSnapshotResolvesOverlapsFiltersInvalidAndMergesAdjacentSpans() {
        let source = "let x = \"🚀\""
        let snapshot = CodeSyntaxSnapshot(
            source: source,
            spans: [
                CodeSyntaxSpan(range: NSRange(location: 0, length: 3), role: .keyword), CodeSyntaxSpan(range: NSRange(location: 0, length: 12), role: .comment),
                CodeSyntaxSpan(range: NSRange(location: 4, length: 1), role: .variable), CodeSyntaxSpan(range: NSRange(location: 9, length: 1), role: .string),
                CodeSyntaxSpan(range: NSRange(location: -1, length: 2), role: .number), CodeSyntaxSpan(range: NSRange(location: 5, length: 0), role: .operator)
            ])

        expectNoDifference(
            snapshot.renderingSpans,
            [
                CodeSyntaxSpan(range: NSRange(location: 0, length: 4), role: .comment), CodeSyntaxSpan(range: NSRange(location: 4, length: 1), role: .variable),
                CodeSyntaxSpan(range: NSRange(location: 5, length: 7), role: .comment)
            ])

        let adjacent = CodeSyntaxSnapshot(
            source: "abcdef", spans: [CodeSyntaxSpan(range: NSRange(location: 0, length: 3), role: .keyword), CodeSyntaxSpan(range: NSRange(location: 3, length: 3), role: .keyword)])
        expectNoDifference(adjacent.renderingSpans, [CodeSyntaxSpan(range: NSRange(location: 0, length: 6), role: .keyword)])
    }
}
