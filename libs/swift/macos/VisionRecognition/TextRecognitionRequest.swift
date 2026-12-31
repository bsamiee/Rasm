internal import Algorithms
public import Foundation
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public protocol TextRecognitionRequest: ImageProcessingRequest {
    var supportedRecognitionLanguages: [Locale.Language] { get }
    var languagePreference: (languages: [Locale.Language], detectsLanguage: Bool) { get set }
}

extension TextRecognitionRequest {
    @discardableResult public mutating func preferLanguages(_ languages: [Locale.Language], detectingLanguage: Bool? = nil) -> [Locale.Language] {
        preferLanguages(languages, among: languages.isEmpty ? [] : supportedRecognitionLanguages, detectingLanguage: detectingLanguage)
    }

    @discardableResult mutating func preferLanguages(_ languages: [Locale.Language], among supported: [Locale.Language], detectingLanguage: Bool? = nil) -> [Locale.Language] {
        let current = languagePreference
        let matches = languages.map { language in (language: language, match: language.bestMatch(among: supported)) }
        let matched = Array(matches.compactMap(\.match).uniqued())
        languagePreference = (matched.isEmpty ? current.languages : matched, detectingLanguage ?? current.detectsLanguage)
        return matches.compactMap { $0.match == nil ? $0.language : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognizeTextRequest: TextRecognitionRequest {
    public var languagePreference: (languages: [Locale.Language], detectsLanguage: Bool) {
        get { (recognitionLanguages, automaticallyDetectsLanguage) }
        set { (recognitionLanguages, automaticallyDetectsLanguage) = newValue }
    }
}

extension RecognizeDocumentsRequest: TextRecognitionRequest {
    public var languagePreference: (languages: [Locale.Language], detectsLanguage: Bool) {
        get { (textRecognitionOptions.recognitionLanguages, textRecognitionOptions.automaticallyDetectLanguage) }
        set { (textRecognitionOptions.recognitionLanguages, textRecognitionOptions.automaticallyDetectLanguage) = newValue }
    }
}

extension Locale.Language {
    public func bestMatch(among supported: [Self]) -> Self? {
        supported.first(where: { $0 == self }) ?? supported.first(where: isEquivalent(to:))
            ?? languageCode.flatMap { code in
                let requested = script
                let regional = supported.filter { $0.languageCode == code && $0.script == requested }
                let preferred = regional.isEmpty ? nil : Bundle.preferredLocalizations(from: regional.map(\.minimalIdentifier), forPreferences: [minimalIdentifier]).first
                return regional.first { $0.minimalIdentifier == preferred }
            }
    }
}

extension RecognizedTextObservation { package static func candidateCount(_ requested: Int) -> Int { min(10, max(1, requested)) } }
