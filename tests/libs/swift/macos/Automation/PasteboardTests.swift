internal import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import CustomDump
internal import Foundation
internal import ImageIO
internal import TestSupport
internal import Testing
internal import UniformTypeIdentifiers

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private func withPasteboard<Value>(_ body: (NSPasteboard.Name) async throws -> Value) async throws -> Value {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    return try await body(board.name)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct PasteboardTests {
    @Test func concealmentFollowsTheReaderEvenWhenThePasteboardIsUnchanged() async throws {
        try await withPasteboard { name in
            let board = NSPasteboard(name: name)
            let marker = NSPasteboard.PasteboardType("com.example.private")
            board.declareTypes([.string, marker], owner: nil)
            try #require(board.setString("draft", forType: .string))
            try #require(board.setData(Data(), forType: marker))
            let hidden = try await Automation::Pasteboard(reading: true, from: name, policy: .init(concealedTypes: [marker]))
            let visible = try await Automation::Pasteboard(reading: true, from: name)
            #expect(hidden.changeCount == visible.changeCount)
            expectNoDifference(hidden.content, .concealed)
            expectNoDifference(visible.content, .text(value: "draft"))
        }
    }

    @Test(.temporaryFolder) func whatIsCopiedIsReadBack() async throws {
        let folder = try TemporaryFolder.current.url.resolvingSymlinksInPath()
        let files = try ["first.txt", "second.txt"].map { name in
            let url = folder.appending(component: name, directoryHint: .notDirectory)
            try Data(name.utf8).write(to: url)
            return url
        }
        let copies: [Automation::Pasteboard.Content] = [.text(value: "copied"), .styled(value: "copied", html: "<b>copied</b>"), .files(urls: files)]
        try await withPasteboard { name in
            try await copies.async.forEach { content in
                _ = try await Automation::Pasteboard.write(content, to: name)
                let read = try await Automation::Pasteboard(reading: true, from: name)
                expectNoDifference(read.content, content)
            }
        }
    }

    @Test func aPictureOfAnyFormatIsReadAsPNG() async throws {
        let gif = try #require(Data(base64Encoded: "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"))
        let read = try await withPasteboard { name in
            _ = try await Automation::Pasteboard.write(.image(data: gif), to: name)
            return try await Automation::Pasteboard(reading: true, from: name).content
        }
        let picture: Data? =
            switch read {
            case .image(let data)?: data
            case .text?, .styled?, .files?, .withheld?, .concealed?, nil: nil
            }
        let type = CGImageSourceCreateWithData(try #require(picture) as CFData, nil).flatMap(CGImageSourceGetType)
        expectNoDifference(type as String?, UTType.png.identifier)
    }

    @Test func richTextAnAppCopiedWithoutHTMLKeepsItsStyle() async throws {
        let read = try await withPasteboard { name in
            let board = NSPasteboard(name: name)
            board.declareTypes([.rtf, .string], owner: nil)
            board.setData(Data(#"{\rtf1\ansi plain {\b heavy}}"#.utf8), forType: .rtf)
            board.setString("plain heavy", forType: .string)
            return try await Automation::Pasteboard(reading: true, from: name).content
        }
        let styled: (value: String, html: String)? =
            switch read {
            case .styled(let value, let html)?: (value, html)
            case .text?, .files?, .image?, .withheld?, .concealed?, nil: nil
            }
        let (value, html) = try #require(styled)
        expectNoDifference(value, "plain heavy")
        #expect(html.contains("<b>heavy</b>"))
    }

    @Test(arguments: [Automation::Pasteboard.Content.files(urls: []), .image(data: Data("no picture".utf8)), .concealed]) func contentThatCannotBeCopiedLeavesWhatWasCopied(
        content: Automation::Pasteboard.Content
    ) async throws {
        let read = try await withPasteboard { name in
            _ = try await Automation::Pasteboard.write(.text(value: "kept"), to: name)
            await #expect(throws: AutomationError.self) { try await Automation::Pasteboard.write(content, to: name) }
            return try await Automation::Pasteboard(reading: true, from: name).content
        }
        expectNoDifference(read, .text(value: "kept"))
    }

    @Test func replaceContentsReturnsPreparationAndCarriesItOnRefusal() async throws {
        try await withPasteboard { name in
            let board = NSPasteboard(name: name)
            let preparation = try board.replaceContents(with: ["ok" as NSString], preparing: { _ in 41 }, writing: { _, _ in true })
            expectNoDifference(preparation, 41)
            #expect(throws: AutomationError.pasteboardWriteRefused(preparation: 42)) { try board.replaceContents(with: ["fail" as NSString], preparing: { _ in 42 }, writing: { _, _ in false }) }
        }
    }
}
