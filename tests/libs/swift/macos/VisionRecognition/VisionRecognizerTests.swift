internal import CustomDump
internal import Foundation
internal import Testing
internal import VisionRecognition

// --- [TESTS] ---------------------------------------------------------------------------

struct VisionRecognizerTests {
    @Test func matchesRequestedLanguagesByCodeAndScriptAmongTheSupportedOnes() {
        let supported = ["en-US", "fr-FR", "zh-Hans"].map(Locale.Language.init(identifier:))
        let requested = ["en-US", "tlh", "zh-Hant", "zh-Hans"].map(Locale.Language.init(identifier:))
        let result = VisionRecognizer.matchLanguages(requested, against: supported)
        expectNoDifference(result.matched, [supported[0], supported[2]])
        expectNoDifference(result.unmatched, [requested[1], requested[2]])
    }
}
