internal import CasePathsCore
internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct EditorsTests {
    @MainActor private func mounted(_ text: String, mode: EditorHost.Mode = .code(nil), configuration: CodeEditorConfiguration = .init()) -> (controller: EditorTextController, session: EditorSession) {
        let session = EditorSession(document: EditorDocument(.source(text)))
        let controller = EditorTextController()
        controller.sync(EditorHost(title: "Source", session: session, presentation: session.presentation, mode: mode, configuration: configuration))
        return (controller, session)
    }

    @MainActor @Test func textTypedAfterAWritingToolsPanelThatReportsNoEndReachesTheDocument() {
        let (controller, session) = mounted("one")
        let view = controller.scrollView.textView
        controller.textViewWritingToolsWillBegin(view)
        view.insertText("two ", replacementRange: NSRange(0..<0))
        expectNoDifference(session.document.content, .source("two one"))
        #expect(!session.document.hasActiveInput)
    }

    @MainActor @Test func editingCommandsWaitForCompositionInAnotherPane() {
        let document = EditorDocument(.source("first\nsecond"))
        let composing = EditorSession(document: document)
        composing.select([NSRange(6..<12)])
        let editing = EditorSession(document: document)
        composing.hasActiveInput = true
        editing.perform(.indentLines)
        expectNoDifference(document.content, .source("first\nsecond"))
        #expect(!document.undoManager.canUndo)
        composing.hasActiveInput = false
        editing.perform(.indentLines)
        expectNoDifference(document.content, .source("\tfirst\nsecond"))
        expectNoDifference(composing.selectedRanges, [NSRange(7..<13)])
        document.undoManager.undo()
        expectNoDifference(document.content, .source("first\nsecond"))
        expectNoDifference(composing.selectedRanges, [NSRange(6..<12)])
    }

    @Test func editorParkingDefersAndFlushesRestyleAndGutterWork() {
        var parking = EditorParkingState()
        let immediateRestyle = parking.requestRestyle()
        let immediateGutter = parking.requestGutterRefresh()
        #expect(immediateRestyle)
        #expect(immediateGutter)

        let parkedFlush = parking.setParked(true)
        #expect(!parkedFlush.flushRestyle && !parkedFlush.flushGutter)
        let deferredRestyle = parking.requestRestyle()
        let deferredGutter = parking.requestGutterRefresh()
        #expect(!deferredRestyle)
        #expect(!deferredGutter)
        #expect(parking.needsRestyle && parking.needsGutterRefresh)

        let unparkedFlush = parking.setParked(false)
        #expect(unparkedFlush.flushRestyle && unparkedFlush.flushGutter)
        #expect(!parking.needsRestyle && !parking.needsGutterRefresh)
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
        let hasPatternError = invalidRegex.patternError?.is(\.invalidPattern) == true
        #expect(hasPatternError)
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

    @Test func codeLineIndexIncrementalUpdatesMatchFreshParse() {
        var text = "alpha\nbeta\ngamma\ndelta"
        var incremental = CodeLineIndex(text: text)

        let edits: [(range: NSRange, replacement: String)] = [
            (NSRange(location: 6, length: 4), "b1\nb2\nb3"), (NSRange(location: 5, length: 1), " "), (NSRange(location: 0, length: 0), "header\n"), (NSRange(location: 12, length: 6), ""),
            (NSRange(location: 0, length: 0), "\r\n"), (NSRange(location: 0, length: 1), ""), (NSRange(location: 0, length: 0), "\r"), (NSRange(location: 1, length: 1), ""),
            (NSRange(location: 0, length: 0), "🚀")
        ]

        edits.forEach { edit in
            let nsBefore = text as NSString
            let updatedText = nsBefore.replacingCharacters(in: edit.range, with: edit.replacement)
            let editedRange = NSRange(location: edit.range.location, length: edit.replacement.utf16.count)
            incremental.update(text: updatedText as NSString, editedRange: editedRange)
            text = updatedText

            let fresh = CodeLineIndex(text: text)
            expectNoDifference(incremental, fresh)
        }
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
        let rebuilt = CodeSyntaxSnapshot(source: adjacent.source, spans: adjacent.renderingSpans)
        let differs = rebuilt != adjacent
        #expect(differs)
    }
}
