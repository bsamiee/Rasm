public import CoreGraphics
internal import CoreML
internal import Encoding
public import Foundation
internal import ImageIO
internal import Metal
public import Vision

// --- [TYPES] ---------------------------------------------------------------------------

private protocol RecognitionRequest: ImageProcessingRequest {
    associatedtype Parameters: Sendable
    associatedtype Outcome: Encodable, Sendable

    var supportedRecognitionLanguages: [Locale.Language] { get }

    init(_ parameters: Parameters, words: [String], correction: Bool?)
    mutating func selectLanguages(_ languages: [Locale.Language], detectsLanguage: Bool?)
    func outcome(of observations: Result, geometry: RecognitionGeometry) -> Outcome
}

// --- [SERVICES] ------------------------------------------------------------------------

public enum VisionRecognizer: Sendable {
    public static func recognizeDocuments(in image: CGImage, options: RecognitionOptions<DocumentRecognitionParameters>) async throws(VisionRecognitionError) -> RecognizedDocument {
        try await RecognizeDocumentsRequest.recognize(image, options: options)
    }

    public static func recognizeText(in image: CGImage, options: RecognitionOptions<TextRecognitionParameters>) async throws(VisionRecognitionError) -> [RecognizedLine] {
        try await RecognizeTextRequest.recognize(image, options: options)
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
    fileprivate static func recognize(_ image: CGImage, options: RecognitionOptions<Parameters>) async throws(VisionRecognitionError) -> Outcome {
        var request = Self(options.parameters, words: options.words, correction: options.usesLanguageCorrection)
        let supported = request.supportedRecognitionLanguages
        let languages: [Locale.Language] =
            switch VisionRecognizer.matchLanguages(options.languages, against: supported) {
            case (let matched, []): matched
            case (_, let unmatched): throw .init(.unsupportedLanguages(requested: unmatched, supported: supported))
            }
        switch MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) {
        case true: ()
        default:
            let cpu = request.supportedComputeStageDevices[.main]?.first { device in
                switch device {
                case .cpu: true
                default: false
                }
            }
            request.setComputeDevice(cpu, for: .main)
        }
        request.selectLanguages(languages, detectsLanguage: options.automaticallyDetectsLanguage)
        request.regionOfInterest = options.regionOfInterest ?? request.regionOfInterest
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
        let size: CGSize =
            switch options.orientation {
            case .left, .leftMirrored, .right, .rightMirrored: CGSize(width: image.height, height: image.width)
            default: CGSize(width: image.width, height: image.height)
            }
        return request.outcome(of: observations, geometry: RecognitionGeometry(size: size, region: request.regionOfInterest))
    }
}

extension RecognizeDocumentsRequest: RecognitionRequest {
    public static func recognitionLanguages(for requested: [Locale.Language]) -> (matched: [Locale.Language], unmatched: [Locale.Language]) {
        VisionRecognizer.matchLanguages(requested, against: Self().supportedRecognitionLanguages)
    }

    public init(languages: [Locale.Language], words: [String], candidates: Int, barcodes: Bool, minimumTextHeight: MinimumTextHeight) {
        self.init()
        selectLanguages(languages, detectsLanguage: nil)
        textRecognitionOptions.customWords = words
        textRecognitionOptions.maximumCandidateCount = candidates
        barcodeDetectionOptions.enabled = barcodes
        textRecognitionOptions.minimumTextHeightFraction = minimumTextHeight.fraction ?? textRecognitionOptions.minimumTextHeightFraction
    }

    fileprivate init(_ parameters: DocumentRecognitionParameters, words: [String], correction: Bool?) {
        self.init()
        textRecognitionOptions.customWords = words
        textRecognitionOptions.useLanguageCorrection = correction ?? textRecognitionOptions.useLanguageCorrection
        barcodeDetectionOptions.enabled = parameters.detectsBarcodes ?? barcodeDetectionOptions.enabled
        textRecognitionOptions.maximumCandidateCount = parameters.maximumCandidateCount ?? textRecognitionOptions.maximumCandidateCount
        textRecognitionOptions.minimumTextHeightFraction = parameters.minimumTextHeight.fraction ?? textRecognitionOptions.minimumTextHeightFraction
    }

    fileprivate mutating func selectLanguages(_ languages: [Locale.Language], detectsLanguage: Bool?) {
        textRecognitionOptions.recognitionLanguages = languages.isEmpty ? textRecognitionOptions.recognitionLanguages : languages
        textRecognitionOptions.automaticallyDetectLanguage = detectsLanguage ?? languages.isEmpty
    }

    fileprivate func outcome(of observations: [DocumentObservation], geometry: RecognitionGeometry) -> RecognizedDocument {
        RecognizedDocument(
            documents: observations.map { observation in
                RecognizedDocument.Container(observation.document, geometry: geometry) { text in
                    RecognizedDocument.Text(text, candidates: textRecognitionOptions.maximumCandidateCount, geometry: geometry)
                }
            })
    }
}

extension RecognizeTextRequest: RecognitionRequest {
    fileprivate init(_ parameters: TextRecognitionParameters, words: [String], correction: Bool?) {
        self.init()
        recognitionLevel = parameters.level.visionLevel
        customWords = words
        usesLanguageCorrection = correction ?? usesLanguageCorrection
        minimumTextHeightFraction = parameters.minimumTextHeightFraction ?? minimumTextHeightFraction
    }

    fileprivate mutating func selectLanguages(_ languages: [Locale.Language], detectsLanguage: Bool?) {
        automaticallyDetectsLanguage = detectsLanguage ?? languages.isEmpty
        recognitionLanguages = languages.isEmpty ? recognitionLanguages : languages
    }

    fileprivate func outcome(of observations: [RecognizedTextObservation], geometry: RecognitionGeometry) -> [RecognizedLine] {
        observations.map { RecognizedLine($0, candidates: 1, geometry: geometry) }
    }
}
