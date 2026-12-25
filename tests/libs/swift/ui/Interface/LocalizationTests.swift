internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private func bundle(in languages: [String]) throws -> Bundle {
    let folder = try TemporaryFolder.current.url.appending(component: "Offered.bundle")
    try languages.forEach { language in try FileManager.default.createDirectory(at: folder.appending(path: "Contents/Resources/\(language).lproj"), withIntermediateDirectories: true) }
    return try #require(Bundle(url: folder))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct LocalizationTests {
    @Test(.temporaryFolder) func anAppOffersItsLanguagesByTheirOwnNames() throws {
        let languages = try bundle(in: ["Base", "fr", "es", "de"]).offeredLanguages
        expectNoDifference(languages.map(\.nativeName), ["Deutsch", "español", "français"])
        expectNoDifference(languages.map(\.identifier), ["de", "es", "fr"])
    }

    @Test(.temporaryFolder) func twoScriptsOfOneLanguageReadApart() throws {
        let names = try bundle(in: ["zh-Hans", "zh-Hant"]).offeredLanguages.map(\.nativeName)
        expectNoDifference(Set(names).count, 2)
    }
}
