internal import CustomDump
internal import Foundation
internal import Testing
internal import Vision

@testable internal import VisionRecognition

// --- [FIXTURES] ------------------------------------------------------------------------

private func languages(_ identifiers: String...) -> [Locale.Language] { identifiers.map(Locale.Language.init(identifier:)) }

private let supported = languages("en-US", "fr-FR", "zh-Hans")

// --- [TESTS] ---------------------------------------------------------------------------

struct TextRecognitionRequestTests {
    @Test func aLanguageMatchesItsCodeAndScript() {
        expectNoDifference(languages("en-US", "tlh", "zh-Hant", "zh-Hans", "fr-CA").map { language in language.bestMatch(among: supported) }, [supported[0], nil, nil, supported[2], supported[1]])
        expectNoDifference(Locale.Language(identifier: "en-GB").bestMatch(among: languages("en-US")), Locale.Language(identifier: "en-US"))
        expectNoDifference(Locale.Language(identifier: "en-US").bestMatch(among: languages("en", "en-US")), Locale.Language(identifier: "en-US"))
    }

    @Test(arguments: [RecognizeTextRequest(), RecognizeDocumentsRequest()] as [any TextRecognitionRequest]) func aRequestKeepsItsLanguagesWhenNoneMatches(request: any TextRecognitionRequest) {
        var request = request
        let missed = request.preferLanguages(languages("fr-FR", "en-US", "fr-FR", "tlh", "tlh"), among: supported, detectingLanguage: true)
        expectNoDifference(missed, languages("tlh", "tlh"))
        expectNoDifference(request.languagePreference.languages, languages("fr-FR", "en-US"))
        expectNoDifference(request.preferLanguages([]), [])
        expectNoDifference(request.languagePreference.languages, languages("fr-FR", "en-US"))
        #expect(request.languagePreference.detectsLanguage)
        request.preferLanguages(languages("tlh"), among: supported, detectingLanguage: false)
        expectNoDifference(request.languagePreference.languages, languages("fr-FR", "en-US"))
        expectNoDifference(request.languagePreference.detectsLanguage, false)
    }

    @Test func candidatesStayWithinWhatVisionReturns() { expectNoDifference([0, 1, 10, 11].map(RecognizedTextObservation.candidateCount), [1, 1, 10, 10]) }
}
