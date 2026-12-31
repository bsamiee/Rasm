internal import AppKit
internal import CustomDump
internal import Foundation
internal import Observation
internal import SwiftUI
internal import TestSupport
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

@MainActor @Observable private final class Machine {
    let center = NotificationCenter()
    var language = "en"
    var shown: String?

    func host() -> NSView {
        let reader = SearchLocaleReader(
            center: center, current: { Locale(identifier: self.language) }, content: { locale in Color.clear.onChange(of: locale, initial: true) { self.shown = locale.identifier } })
        return Offscreen().host(reader.environment(\.locale, .autoupdatingCurrent), size: CGSize(width: 10, height: 10))
    }
}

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
        let languages = try bundle(in: ["zh-Hans", "zh-Hant"]).offeredLanguages.sorted { lhs, rhs in lhs.identifier < rhs.identifier }
        expectNoDifference(languages.map(\.identifier), ["zh-Hans", "zh-Hant"])
        expectNoDifference(languages.map(\.nativeName), try languages.map { language in try #require(language.localizedString(forIdentifier: language.identifier)) })
        #expect(languages.first?.nativeName != languages.last?.nativeName)
    }

    @MainActor @Test(.timeLimit(.minutes(1))) func anOpenSearchTakesTheLanguageTheMachineChangesTo() async throws {
        let machine = Machine()
        let host = machine.host()
        try #require(await Observations { machine.shown == "en" }.contains(true))
        machine.language = "tr"
        machine.center.post(Locale.CurrentLocaleDidChangeMessage())
        host.layoutSubtreeIfNeeded()
        try #require(await Observations { machine.shown == "tr" }.contains(true))
        withExtendedLifetime(host) {}
    }
}
