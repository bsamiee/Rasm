internal import CustomDump
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct ShortenedTextTests {
    @Test(arguments: [("/Users/sam/Notes/", ["Users/sam/Notes/", "sam/Notes/", "Notes/"]), ("accounts.json", [])] as [(String, [String])]) func aPathLosesWholeFoldersAndKeepsItsLast(
        path: String, endings: [String]
    ) { expectNoDifference(ShortenedText.Parts.path.endings(of: path, limit: 12).map { String($0) }, endings) }

    @Test(
        arguments: [
            ("Interface.Outline.stepping(_:from:)", ["Outline.stepping(_:from:)", "stepping(_:from:)"]), ("std::vector<std::string>::iterator", ["vector<std::string>::iterator", "iterator"]),
            ("Tagged<Order.ID>.RawValue", ["RawValue"]), ("3.14", []), ("0..<count", []), ("cart?.total", []), ("-[NSString initWithFormat:]", []), ("(A) -> B.C", []), ("\"a.b\".count", [])
        ] as [(String, [String])]) func aQualifiedNameLosesItsOuterScopesAlone(name: String, endings: [String])
    { expectNoDifference(ShortenedText.Parts.qualifiedName.endings(of: name, limit: 12).map { String($0) }, endings) }

    @Test(arguments: [-1, 0, 1, 3, 12, 40, 41]) func aLongPathOffersNoMoreChoicesThanAskedAndAlwaysItsLast(limit: Int) {
        let path = (0...40).map { "\($0)" }.joined(separator: "/")
        let endings = ShortenedText.Parts.path.endings(of: path, limit: limit)
        expectNoDifference(endings.count, min(max(0, limit), 40))
        expectNoDifference(endings.last, limit > 0 ? "40" : nil)
        expectNoDifference(endings.map(\.count), Set(endings.map(\.count)).sorted(by: >))
    }

    @MainActor @Test(arguments: ["~/Library/Application Support/Relay/accounts.json", "…Relay/accounts.json", "…accounts.json"]) func aPlaceShowsTheLongestEndingThatFits(shown: String) throws {
        let stage = Offscreen()
        let expected = Text(verbatim: shown).lineLimit(1)
        let size = CGSize(width: stage.host(expected).bounds.width.rounded(.up), height: 24)
        let drawn = try stage.raster(of: ShortenedText(verbatim: "~/Library/Application Support/Relay/accounts.json"), size: size)
        try drawn.expect(matches: stage.raster(of: expected, size: size))
    }
}
