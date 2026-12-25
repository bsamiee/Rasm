internal import CustomDump
internal import Foundation
internal import Interface
internal import SwiftUI
internal import Testing
internal import UniformTypeIdentifiers

// --- [FIXTURES] ------------------------------------------------------------------------

private func symbol(_ name: String) -> Artwork { .symbol(SystemSymbol(name)) }

private let rules = FileIconRules(
    types: [.data: symbol("data"), .sourceCode: symbol("code"), .swiftSource: symbol("swift"), .image: symbol("image")], filenames: ["README.md": symbol("book")],
    folders: ["Sources": .init(symbol("closed"), expanded: symbol("open"))], defaultFolder: .init(symbol("folder")))

// --- [TESTS] ---------------------------------------------------------------------------

struct SymbolsTests {
    @Test(arguments: [(UTType.swiftSource, "swift"), (.cSource, "code"), (.png, "image"), (.pdf, "data"), (.folder, "folder")] as [(UTType, String)]) func theNearestTypeInTheHierarchyDecides(
        type: UTType, expected: String
    ) { expectNoDifference(rules.artwork(for: type), symbol(expected)) }

    @Test(arguments: ["README.md", "readme.md", "ReadMe.MD"]) func aNameMatchesInAnyCaseAheadOfItsType(name: String) { expectNoDifference(rules.artwork(for: .plainText, named: name), symbol("book")) }

    @Test(arguments: [("sources", false, "closed"), ("Sources", true, "open"), ("Tests", true, "folder")]) func aFolderShowsWhetherItIsOpen(name: String, isExpanded: Bool, expected: String) {
        expectNoDifference(rules.artwork(for: .folder, named: name, isExpanded: isExpanded), symbol(expected))
    }

    @Test func aTypeNoRuleCoversIsLeftToTheSystem() { expectNoDifference(FileIconRules(types: [.image: symbol("image")]).artwork(for: .pdf), nil) }
}
