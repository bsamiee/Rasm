internal import CustomDump
internal import Foundation
internal import Interface
internal import Testing

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct EditorsTests {
    @Test
    func codeLineIndexHandlesEmptyCRLFAndSurrogatePairs() {
        let empty = CodeLineIndex()
        expectNoDifference(empty.lineCount, 1)
        expectNoDifference(empty.lineRange(forLine: 0), NSRange(location: 0, length: 0))
        expectNoDifference(empty.position(atUTF16Offset: 0), CodeLinePosition(line: 0, column: 0))

        let text = "let a = \"🚀\"\r\nlet b = 2\n"
        let index = CodeLineIndex(text: text)
        expectNoDifference(index.lineCount, 3)
        expectNoDifference(index.lineStarts, [0, 14, 24])
        expectNoDifference(index.lineIndex(atUTF16Offset: -5), 0)
        expectNoDifference(index.lineIndex(atUTF16Offset: 13), 0)
        expectNoDifference(index.lineIndex(atUTF16Offset: 14), 1)
        expectNoDifference(index.lineIndex(atUTF16Offset: 999), 2)

        let pos = index.position(atUTF16Offset: 18)
        expectNoDifference(pos, CodeLinePosition(line: 1, column: 4))
        expectNoDifference(index.utf16Offset(at: pos), 18)
        expectNoDifference(index.lineRange(forLine: 1), NSRange(location: 14, length: 10))
    }

    @Test
    func codeLineIndexIncrementalUpdatesMatchFreshParse() {
        var text = "alpha\nbeta\ngamma\ndelta"
        var incremental = CodeLineIndex(text: text)

        let edits: [(range: NSRange, replacement: String)] = [
            (NSRange(location: 6, length: 4), "b1\nb2\nb3"),
            (NSRange(location: 5, length: 1), " "),
            (NSRange(location: 0, length: 0), "header\n"),
            (NSRange(location: 12, length: 6), ""),
            (NSRange(location: 0, length: 0), "\r\n"),
            (NSRange(location: 0, length: 1), ""),
            (NSRange(location: 0, length: 0), "\r"),
            (NSRange(location: 1, length: 1), ""),
            (NSRange(location: 0, length: 0), "🚀"),
        ]

        for edit in edits {
            let nsBefore = text as NSString
            let delta = edit.replacement.utf16.count - edit.range.length
            let updatedText = nsBefore.replacingCharacters(in: edit.range, with: edit.replacement)
            let editedRange = NSRange(location: edit.range.location, length: edit.replacement.utf16.count)
            incremental.update(text: updatedText as NSString, editedRange: editedRange, changeInLength: delta)
            text = updatedText

            let fresh = CodeLineIndex(text: text)
            expectNoDifference(incremental, fresh)
        }
    }

    @Test
    func codeSyntaxSnapshotResolvesOverlapsFiltersInvalidAndMergesAdjacentSpans() {
        let source = "let x = \"🚀\""
        let snapshot = CodeSyntaxSnapshot(
            source: source,
            spans: [
                CodeSyntaxSpan(range: NSRange(location: 0, length: 3), role: .keyword),
                CodeSyntaxSpan(range: NSRange(location: 0, length: 12), role: .comment),
                CodeSyntaxSpan(range: NSRange(location: 4, length: 1), role: .variable),
                CodeSyntaxSpan(range: NSRange(location: 9, length: 1), role: .string),
                CodeSyntaxSpan(range: NSRange(location: -1, length: 2), role: .number),
                CodeSyntaxSpan(range: NSRange(location: 5, length: 0), role: .operator),
            ],
        )

        expectNoDifference(
            snapshot.renderingSpans,
            [
                CodeSyntaxSpan(range: NSRange(location: 0, length: 4), role: .comment),
                CodeSyntaxSpan(range: NSRange(location: 4, length: 1), role: .variable),
                CodeSyntaxSpan(range: NSRange(location: 5, length: 7), role: .comment),
            ],
        )

        let adjacent = CodeSyntaxSnapshot(
            source: "abcdef",
            spans: [
                CodeSyntaxSpan(range: NSRange(location: 0, length: 3), role: .keyword),
                CodeSyntaxSpan(range: NSRange(location: 3, length: 3), role: .keyword),
            ],
        )
        expectNoDifference(adjacent.renderingSpans, [CodeSyntaxSpan(range: NSRange(location: 0, length: 6), role: .keyword)])
        let copy = adjacent
        expectNoDifference(copy, adjacent)
        let rebuilt = CodeSyntaxSnapshot(source: adjacent.source, spans: adjacent.renderingSpans)
        let differs = rebuilt != adjacent
        #expect(differs)
    }

    @Test
    func editorParkingDefersAndFlushesRestyleAndGutterWork() {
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

    @Test
    func findReplaceEngineSearchesStepsAndReplacesDeterministically() throws {
        let text = "Foo foo foobar foo"
        let wholeWord = FindReplaceEngine.search(
            FindQuery(pattern: "foo", options: [.wholeWord, .wrapAround]),
            in: text,
        )
        expectNoDifference(wholeWord.patternError, nil)
        expectNoDifference(wholeWord.matches.count, 3)

        let caseSensitive = FindReplaceEngine.search(
            FindQuery(pattern: "Foo", options: [.caseSensitive]),
            in: text,
        )
        expectNoDifference(caseSensitive.matches.count, 1)

        let invalidRegex = FindReplaceEngine.search(
            FindQuery(pattern: "[unterminated", options: [.regularExpression]),
            in: text,
        )
        let hasPatternError = invalidRegex.patternError != nil
        #expect(hasPatternError)
        #expect(invalidRegex.matches.isEmpty)

        expectNoDifference(FindReplaceEngine.stepIndex(current: 2, count: 3, direction: .next, wrapAround: true), 0)
        expectNoDifference(FindReplaceEngine.stepIndex(current: 2, count: 3, direction: .next, wrapAround: false), 2)
        expectNoDifference(FindReplaceEngine.stepIndex(current: 0, count: 3, direction: .previous, wrapAround: true), 2)

        let replaced = try #require(
            FindReplaceEngine.replacingAll(
                in: "v1 v23",
                with: FindQuery(pattern: "v(\\d+)", replacement: "r$1", options: [.regularExpression]),
            )
        )
        expectNoDifference(replaced.text, "r1 r23")
        expectNoDifference(replaced.count, 2)
    }
}
