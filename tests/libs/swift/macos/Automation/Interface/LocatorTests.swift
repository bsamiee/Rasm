internal import AppKit
internal import CustomDump
internal import Foundation
internal import Testing
internal import UniformTypeIdentifiers

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct LocatorTests {
    @Test func distinguishesSiblingsByFirstUniqueKey() {
        let steps: [Locator.Step] = Locator.Step.distinguish([
            (role: .button, keys: [.identifier(value: "save"), .label(value: "save"), .sole]), (role: .button, keys: [.label(value: "save"), .sole]), (role: .button, keys: [.sole])
        ])
        expectNoDifference(steps.map(\.key), [.identifier(value: "save"), .label(value: "save"), .sole])
    }

    @Test func preservesDocumentTypeTextWhileDistinguishingDistinctFileURLs() throws {
        let urls: [URL] = ["A", "B"].map { name in URL(filePath: "/Users/Shared").appending(component: name).appendingPathExtension(for: .plainText) }
        let locators = Locator.Step.distinguish(urls.map { url in (role: NSAccessibility.Role.window, keys: [.document(at: url), .sole]) }).map { step in Locator(steps: [step]) }
        #expect(locators[0] != locators[1])
        expectNoDifference(try locators.map { locator in try locator.text() }, Array(repeating: #"[{"key":{"document":{"type":"public.plain-text"}},"role":"AXWindow"}]"#, count: 2))
    }

    @Test func keysTextHoldingAFileNameOrAnAccountNameByItsOwner() throws {
        let home = URL(filePath: "/Users/jane", directoryHint: .isDirectory)
        let (report, revision) = (URL(filePath: "/Users/jane/report.txt"), URL(filePath: "/Users/jane/report 2.md"))
        let page = try #require(URL(string: "https://example.com/edit"))
        let names = Locator.PrivateNames(documents: [report, revision, page], account: [("Jané Doe", home), ("jane", home)])
        let texts = ["Do you want to keep “report.txt”?", "Save REPORT as…", "Close report 2.md", "Log Out Jane Doe…", "/Users/jane/Desktop", "Reporting", "Log Out…", "Doe", "Edit", "…"]
        expectNoDifference(
            texts.map { text in Locator.Step.Key.label(folding: text, withholding: names) },
            [
                .document(at: report), .document(at: report), .document(at: revision), .document(at: home), .document(at: home), .label(value: "reporting"), .label(value: "logout…"),
                .label(value: "doe"), .label(value: "edit"), .label(value: "…")
            ])
    }

    @Test func roundTripsStoredLocatorStringsThroughCodable() throws {
        let stored: [String] = [
            #"[{"key":{"identifier":{"value":"toolbar"}},"role":"AXWindow"},{"key":{"document":{"type":"public.plain-text"}},"role":"AXTextArea"}]"#,
            #"[{"key":{"label":{"value":"saveas"}},"role":"AXMenuItem"},{"key":{"sole":{}},"role":"AXMenu"},{"key":{"members":{}},"role":"AXRadioButton"}]"#,
            #"[{"key":{"offset":{"by":2}},"role":"AXButton"},{"key":{"offset":{"by":1,"from":{"key":{"sole":{}},"role":"AXGroup"}}},"role":"AXRow"}]"#
        ]
        let decoded = try JSONDecoder().decode([Locator].self, from: JSONEncoder().encode(stored))
        let encodedText = String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self)
        expectNoDifference(try JSONDecoder().decode([String].self, from: Data(encodedText.utf8)), stored)
    }
}
