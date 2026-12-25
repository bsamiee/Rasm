internal import CustomDump
internal import Foundation
internal import Testing
internal import VisionRecognition

// --- [TESTS] ---------------------------------------------------------------------------

struct TextRecognitionRequestTests {
    @Test func matchesALanguageByCodeAndScriptAmongTheSupportedOnes() {
        let supported = ["en-US", "fr-FR", "zh-Hans"].map(Locale.Language.init(identifier:))
        let requested = ["en-US", "tlh", "zh-Hant", "zh-Hans"].map(Locale.Language.init(identifier:))
        expectNoDifference(requested.map { language in language.bestMatch(among: supported) }, [supported[0], nil, nil, supported[2]])
    }
}
