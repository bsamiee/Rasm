public import CoreGraphics
public import Foundation
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

private protocol RecognitionRequest: ImageProcessingRequest {
    associatedtype Parameters: Sendable

    var supportedRecognitionLanguages: [Locale.Language] { get }

    init(_ options: RecognitionOptions<Parameters>) throws(VisionRecognitionError)
    mutating func selectLanguages(_ languages: [Locale.Language], detectsLanguage: Bool?)
}

// --- [SERVICES] ------------------------------------------------------------------------

public enum VisionRecognizer: Sendable {
    public static func recognizeDocuments(in image: CGImage, options: RecognitionOptions<DocumentRecognitionParameters>) async throws(VisionRecognitionError) -> RecognizedDocument {
        let (documents, request) = try await observeDocuments(in: image, options: options)
        let geometry = RecognitionGeometry(image, orientation: options.orientation, region: request.regionOfInterest)
        let candidates = request.textRecognitionOptions.maximumCandidateCount
        return RecognizedDocument(
            documents: documents.map { observation in
                RecognizedDocument.Container(observation.document, geometry: geometry) { text in RecognizedDocument.Text(text, candidates: candidates, geometry: geometry) }
            })
    }

    public static func recognizeText(in image: CGImage, options: RecognitionOptions<TextRecognitionParameters>) async throws(VisionRecognitionError) -> [RecognizedLine] {
        let (observations, request) = try await RecognizeTextRequest.recognize(image, options: options)
        let geometry = RecognitionGeometry(image, orientation: options.orientation, region: request.regionOfInterest)
        return observations.map { RecognizedLine($0, candidates: 1, geometry: geometry) }
    }

    public static func observeDocuments(
        in image: CGImage, options: RecognitionOptions<DocumentRecognitionParameters>, allowingLanguageFallback: Bool = false
    ) async throws(VisionRecognitionError) -> (documents: [DocumentObservation], request: RecognizeDocumentsRequest) {
        try await RecognizeDocumentsRequest.recognize(image, options: options, allowingLanguageFallback: allowingLanguageFallback)
    }

    public static func matchLanguages(_ requested: [Locale.Language], against supported: [Locale.Language]) -> (matched: [Locale.Language], unmatched: [Locale.Language]) {
        let resolved = requested.map { language in
            let languageScript = language.script ?? Locale.Language(identifier: language.maximalIdentifier).script
            let equivalent = supported.filter { candidate in
                let script = candidate.script ?? Locale.Language(identifier: candidate.maximalIdentifier).script
                return candidate.languageCode == language.languageCode && script == languageScript
            }
            let identifiers = equivalent.map(\.minimalIdentifier)
            let preferred = Bundle.preferredLocalizations(from: identifiers, forPreferences: [language.minimalIdentifier]).first.flatMap(identifiers.firstIndex(of:)).map { equivalent[$0] }
            return (requested: language, matched: preferred)
        }
        return (resolved.compactMap(\.matched), resolved.compactMap { $0.matched == nil ? $0.requested : nil })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RecognitionRequest {
    fileprivate static func recognize(_ image: CGImage, options: RecognitionOptions<Parameters>, allowingLanguageFallback: Bool = false) async throws(VisionRecognitionError) -> (Result, Self) {
        var request = try Self(options)
        let supported = request.supportedRecognitionLanguages
        let languages: [Locale.Language] =
            switch VisionRecognizer.matchLanguages(options.languages, against: supported) {
            case (let matched, []): matched
            case (let matched, _) where allowingLanguageFallback: matched
            case (_, let unmatched): throw .init(.unsupportedLanguages(requested: unmatched, supported: supported))
            }
        request.selectLanguages(languages, detectsLanguage: options.automaticallyDetectsLanguage)
        switch options.regionOfInterest {
        case nil: break
        case let region? where region.cgRect.isRecognitionRegion: request.regionOfInterest = region
        case _?: throw .init(.vision(VisionError.invalidArgument("Region lies outside the unit square") as NSError))
        }
        let classified = { (error: any Error) -> VisionRecognitionError.Reason in
            switch error {
            case is CancellationError, VisionError.requestCancelled: .cancelled
            default: .vision(error as NSError)
            }
        }
        let observations: Self.Result = try await VisionRecognitionError.catching(as: classified) { () async throws(any Error) in
            try Task.checkCancellation()
            return try await request.perform(on: image, orientation: options.orientation)
        }
        return (observations, request)
    }
}

extension RecognizeDocumentsRequest: RecognitionRequest {
    fileprivate init(_ options: RecognitionOptions<DocumentRecognitionParameters>) throws(VisionRecognitionError) {
        self.init()
        let parameters = options.parameters
        textRecognitionOptions.customWords = options.words
        textRecognitionOptions.useLanguageCorrection = options.usesLanguageCorrection ?? textRecognitionOptions.useLanguageCorrection
        barcodeDetectionOptions.enabled = parameters.detectsBarcodes ?? barcodeDetectionOptions.enabled
        textRecognitionOptions.maximumCandidateCount =
            switch parameters.maximumCandidateCount {
            case nil: textRecognitionOptions.maximumCandidateCount
            case let count? where DocumentRecognitionParameters.candidateCountRange.contains(count): count
            case _?: throw .init(.vision(VisionError.invalidArgument("Count lies outside \(DocumentRecognitionParameters.candidateCountRange)") as NSError))
            }
        textRecognitionOptions.minimumTextHeightFraction = try resolvedTextHeight(parameters.minimumTextHeight.fraction, default: textRecognitionOptions.minimumTextHeightFraction)
    }

    fileprivate mutating func selectLanguages(_ languages: [Locale.Language], detectsLanguage: Bool?) {
        textRecognitionOptions.recognitionLanguages = languages.isEmpty ? textRecognitionOptions.recognitionLanguages : languages
        textRecognitionOptions.automaticallyDetectLanguage = detectsLanguage ?? languages.isEmpty
    }
}

extension RecognizeTextRequest: RecognitionRequest {
    fileprivate init(_ options: RecognitionOptions<TextRecognitionParameters>) throws(VisionRecognitionError) {
        self.init()
        recognitionLevel = options.parameters.level
        customWords = options.words
        usesLanguageCorrection = options.usesLanguageCorrection ?? usesLanguageCorrection
        minimumTextHeightFraction = try resolvedTextHeight(options.parameters.minimumTextHeightFraction, default: minimumTextHeightFraction)
    }

    fileprivate mutating func selectLanguages(_ languages: [Locale.Language], detectsLanguage: Bool?) {
        automaticallyDetectsLanguage = detectsLanguage ?? languages.isEmpty
        recognitionLanguages = languages.isEmpty ? recognitionLanguages : languages
    }
}

private func resolvedTextHeight(_ fraction: Float?, default minimum: Float) throws(VisionRecognitionError) -> Float {
    switch fraction {
    case nil: minimum
    case let value? where (0...1).contains(value): value
    case _?: throw .init(.vision(VisionError.invalidArgument("Fraction lies outside 0...1") as NSError))
    }
}
