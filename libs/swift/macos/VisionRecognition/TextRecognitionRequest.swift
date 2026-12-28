internal import Algorithms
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
        let supported = languages.isEmpty ? [] : supportedRecognitionLanguages
        let matches = languages.map { language in (language: language, match: language.bestMatch(among: supported)) }
        let matched = Array(matches.compactMap(\.match).uniqued())
        languagePreference = (matched.isEmpty ? languagePreference.languages : matched, detectingLanguage ?? languagePreference.detectsLanguage)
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
        let count = RecognizedTextObservation.candidateCount(maximumCandidateCount)
        return observations.map { line in RecognizedLine(line, candidates: count, in: space) }
    }
}

extension RecognizeDocumentsRequest: TextRecognitionRequest {
    public var languagePreference: (languages: [Locale.Language], detectsLanguage: Bool) {
        get { (textRecognitionOptions.recognitionLanguages, textRecognitionOptions.automaticallyDetectLanguage) }
        set { (textRecognitionOptions.recognitionLanguages, textRecognitionOptions.automaticallyDetectLanguage) = newValue }
    }

    public func documents(in source: RecognitionSource, orientation: CGImagePropertyOrientation? = nil, detectsData: Bool = true) async throws(RecognitionError) -> [RecognizedDocument] {
        var request = self
        let count = RecognizedTextObservation.candidateCount(textRecognitionOptions.maximumCandidateCount)
        request.textRecognitionOptions.maximumCandidateCount = count
        let (observations, space) = try await source.recognize(request, orientation: orientation)
        return observations.map { RecognizedDocument($0.document, candidates: count, detectsData: detectsData, in: space) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizedTextObservation { package static func candidateCount(_ requested: Int) -> Int { min(10, max(1, requested)) } }

extension Locale.Language {
    public func bestMatch(among supported: [Self]) -> Self? {
        switch supported.first(where: { $0 == self }) ?? supported.first(where: isEquivalent(to:)) {
        case let match?: return match
        case nil:
            let regional = supported.filter { $0.languageCode == languageCode && $0.script == script }
            let identifiers = regional.map(\.minimalIdentifier)
            return Bundle.preferredLocalizations(from: identifiers, forPreferences: [minimalIdentifier]).first.flatMap(identifiers.firstIndex).map { regional[$0] }
        }
    }
}
