package import Foundation
package import Vision

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizeDocumentsRequest {
    // --- [LANGUAGES]

    static let supported: [Locale.Language] = Self().supportedRecognitionLanguages

    package static func recognitionLanguages(for requested: [Locale.Language]) -> (matched: [Locale.Language], unmatched: [Locale.Language]) {
        let identifiers: [String] = supported.map(\.minimalIdentifier)
        let matches: [(requested: Locale.Language, match: Locale.Language?)] = requested.map { language in
            let match: Locale.Language? = Bundle.preferredLocalizations(from: identifiers, forPreferences: [language.minimalIdentifier]).first
                .flatMap { identifier in identifiers.firstIndex(of: identifier).map { index in supported[index] } }
                .flatMap { found in found.languageCode == language.languageCode ? found : nil }
            return (language, match)
        }
        return (matches.compactMap(\.match), matches.filter { entry in entry.match == nil }.map(\.requested))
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
