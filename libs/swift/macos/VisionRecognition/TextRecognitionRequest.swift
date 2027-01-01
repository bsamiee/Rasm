internal import Algorithms
public import Foundation
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

public protocol TextRecognitionRequest: ImageProcessingRequest {
    var supportedRecognitionLanguages: [Locale.Language] { get }
    var languagePreference: (languages: [Locale.Language], detectsLanguage: Bool) { get set }
    var usesLanguageCorrection: Bool { get set }
    var customWords: [String] { get set }
    var minimumTextHeightFraction: Float { get set }
}

extension TextRecognitionRequest {
    @discardableResult public mutating func preferLanguages(_ languages: [Locale.Language], detectingLanguage: Bool? = nil) -> [Locale.Language] {
        preferLanguages(languages, among: languages.isEmpty ? [] : supportedRecognitionLanguages, detectingLanguage: detectingLanguage)
    }

    @discardableResult mutating func preferLanguages(_ languages: [Locale.Language], among supported: [Locale.Language], detectingLanguage: Bool? = nil) -> [Locale.Language] {
        let matches = languages.map { $0.bestMatch(among: supported) }
        let matched = Array(matches.compacted().uniqued())
        let current = languagePreference
        languagePreference = (matched.isEmpty ? current.languages : matched, detectingLanguage ?? current.detectsLanguage)
        return zip(languages, matches).compactMap { language, match in match == nil ? language : nil }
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
    public var usesLanguageCorrection: Bool {
        get { textRecognitionOptions.useLanguageCorrection }
        set { textRecognitionOptions.useLanguageCorrection = newValue }
    }
    public var customWords: [String] {
        get { textRecognitionOptions.customWords }
        set { textRecognitionOptions.customWords = newValue }
    }
    public var minimumTextHeightFraction: Float {
        get { textRecognitionOptions.minimumTextHeightFraction }
        set { textRecognitionOptions.minimumTextHeightFraction = newValue }
    }
}

extension Locale.Language {
    var identifiedCode: Locale.LanguageCode? { languageCode.flatMap { $0 == .unidentified ? nil : $0 } }

    public func bestMatch(among supported: [Self]) -> Self? {
        func regionalMatch(_ code: Locale.LanguageCode) -> Self? {
            let requested = script
            let regional = supported.filter { $0.languageCode == code && $0.script == requested }
            lazy var identifiers = regional.map(\.minimalIdentifier)
            return regional.count > 1
                ? Bundle.preferredLocalizations(from: identifiers, forPreferences: [minimalIdentifier]).first.flatMap(identifiers.firstIndex(of:)).map { regional[$0] } : regional.first
        }
        return identifiedCode.flatMap { code in supported.first { $0 == self } ?? supported.first { $0.identifiedCode != nil && isEquivalent(to: $0) } ?? regionalMatch(code) }
    }
}

extension RecognizedTextObservation {
    public static let candidateCountRange = 1...10

    public static func candidateCount(_ requested: Int) -> Int { min(candidateCountRange.upperBound, max(candidateCountRange.lowerBound, requested)) }
}
