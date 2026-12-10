package import Foundation
package import Vision

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizeDocumentsRequest {
    // --- [LANGUAGES]

    static let supported: [Locale.Language] = Self().supportedRecognitionLanguages

    package static func recognitionLanguages(for requested: [Locale.Language]) -> (matched: [Locale.Language], unmatched: [Locale.Language]) {
        matchRecognitionLanguages(requested, against: supported)
    }

    // --- [REQUEST]

    package init(languages: [Locale.Language], words: [String], candidates: Int, barcodes: Bool) {
        self.init()
        textRecognitionOptions.recognitionLanguages = languages.isEmpty ? textRecognitionOptions.recognitionLanguages : languages
        textRecognitionOptions.minimumTextHeightFraction = 0
        textRecognitionOptions.customWords = words
        textRecognitionOptions.maximumCandidateCount = candidates
        barcodeDetectionOptions.enabled = barcodes
    }
}

extension RecognizeTextRequest {
    static let supported: [Locale.Language] = Self().supportedRecognitionLanguages

    init(languages: [Locale.Language], words: [String], level: RecognitionLevel) {
        self.init()
        recognitionLevel = level
        automaticallyDetectsLanguage = languages.isEmpty
        recognitionLanguages = languages.isEmpty ? recognitionLanguages : languages
        customWords = words
    }
}

func matchRecognitionLanguages(_ requested: [Locale.Language], against supported: [Locale.Language]) -> (matched: [Locale.Language], unmatched: [Locale.Language]) {
    let identifiers: [String] = supported.map(\.minimalIdentifier)
    let byIdentifier: [String: Locale.Language] = Dictionary(zip(identifiers, supported), uniquingKeysWith: { first, _ in first })
    let resolved: [(requested: Locale.Language, matched: Locale.Language?)] = requested.map { language in
        let matched: Locale.Language? = Bundle.preferredLocalizations(from: identifiers, forPreferences: [language.minimalIdentifier]).first
            .flatMap { identifier in byIdentifier[identifier] }
            .flatMap { found in found.languageCode == language.languageCode ? found : nil }
        return (requested: language, matched: matched)
    }
    return (
        matched: resolved.compactMap(\.matched),
        unmatched: resolved.compactMap { item in item.matched == nil ? item.requested : nil },
    )
}
