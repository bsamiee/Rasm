public import Foundation
public import ImageIO
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public protocol TextRecognitionRequest: ImageProcessingRequest {
    var supportedRecognitionLanguages: [Locale.Language] { get }
    var languagePreference: (languages: [Locale.Language], detectsLanguage: Bool) { get set }
}

extension TextRecognitionRequest {
    @discardableResult public mutating func preferLanguages(_ languages: [Locale.Language], detectingLanguage: Bool? = nil) -> [Locale.Language] {
        let supported = supportedRecognitionLanguages
        let matches = languages.map { language in (language: language, match: language.bestMatch(among: supported)) }
        let matched = matches.compactMap(\.match)
        languagePreference = (matched.isEmpty ? languagePreference.languages : matched, detectingLanguage ?? matched.isEmpty)
        return matches.filter { $0.match == nil }.map(\.language)
    }

    public func observations(in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil) async throws(RecognitionError) -> Result {
        try await source.recognize(self, orientation: orientation).observations
    }
}

extension RecognizeTextRequest: TextRecognitionRequest {
    public var languagePreference: (languages: [Locale.Language], detectsLanguage: Bool) {
        get { (recognitionLanguages, automaticallyDetectsLanguage) }
        set { (recognitionLanguages, automaticallyDetectsLanguage) = newValue }
    }

    public func lines(in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil, maximumCandidateCount: Int = 1) async throws(RecognitionError) -> [RecognizedLine] {
        let (observations, space) = try await source.recognize(self, orientation: orientation)
        return observations.map { line in RecognizedLine(line, candidates: maximumCandidateCount, in: space) }
    }
}

extension RecognizeDocumentsRequest: TextRecognitionRequest {
    public var languagePreference: (languages: [Locale.Language], detectsLanguage: Bool) {
        get { (textRecognitionOptions.recognitionLanguages, textRecognitionOptions.automaticallyDetectLanguage) }
        set { (textRecognitionOptions.recognitionLanguages, textRecognitionOptions.automaticallyDetectLanguage) = newValue }
    }

    public func documents(in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil) async throws(RecognitionError) -> [RecognizedDocument] {
        let (observations, space) = try await source.recognize(self, orientation: orientation)
        return observations.map { observation in RecognizedDocument(observation.document, candidates: textRecognitionOptions.maximumCandidateCount, in: space) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Locale.Language {
    private var writtenScript: Locale.Script? { script ?? Self(identifier: maximalIdentifier).script }

    public func bestMatch(among supported: [Self]) -> Self? {
        let equivalent = supported.filter { candidate in candidate.languageCode == languageCode && candidate.writtenScript == writtenScript }
        let identifiers = equivalent.map(\.minimalIdentifier)
        return Bundle.preferredLocalizations(from: identifiers, forPreferences: [minimalIdentifier]).first.flatMap(identifiers.firstIndex).map { index in equivalent[index] }
    }
}
