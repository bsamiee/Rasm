internal import Concurrency
public import CoreFoundation
public import CoreGraphics
internal import Darwin
public import DarwinExportsABI
internal import Dispatch
internal import Encoding
internal import Foundation
internal import ImageIO
internal import System
internal import Vision
internal import VisionRecognition

// --- [VALUES] --------------------------------------------------------------------------

private let recognitionQueue = DispatchSerialQueue(label: String(reflecting: RecognitionJob.self), qos: .userInitiated)

// --- [TYPES] ---------------------------------------------------------------------------

private struct Bounded<Value: Comparable & Decodable & Numeric & Sendable, let lower: Int, let upper: Int>: Decodable, Sendable {
    let value: Value

    init(from decoder: any Decoder) throws(any Error) {
        value =
            switch (Value(exactly: lower), Value(exactly: upper)) {
            case (let lower?, let upper?): try decoder.decode(within: lower...upper)
            case (_, _): throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "\(Value.self) cannot represent \(lower)...\(upper)"))
            }
    }
}

private enum TextLevel: String, Decodable, Sendable {
    case accurate = "Accurate"
    case fast = "Fast"
}

private struct RecognitionOptions<Level: Decodable & Sendable, Detection: Decodable & Sendable>: Decodable, Sendable {
    struct Region: Decodable, Sendable {
        private struct Bounds: Decodable {
            let x: Double
            let y: Double
            let width: Double
            let height: Double
        }

        let rect: NormalizedRect

        init(from decoder: any Decoder) throws(any Error) {
            let bounds = try Bounds(from: decoder)
            let frame = CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
            let image = NormalizedRect.fullImage.cgRect
            rect = if bounds.width > 0 && bounds.height > 0 && image.contains(frame.origin) && image.contains(frame) {
                NormalizedRect(normalizedRect: frame).verticallyFlipped()
            } else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Region lies outside the unit square"))
            }
        }
    }

    let languages: [String]
    let words: [String]
    let automaticallyDetectsLanguage: Bool?
    let usesLanguageCorrection: Bool?
    let regionOfInterest: Region?
    let orientation: Bounded<UInt32, 1, 8>?
    let level: Level?
    let minimumTextHeightFraction: Bounded<Float, 0, 1>?
    let maximumCandidateCount: Bounded<Int, 1, 10>?
    let detectsBarcodes: Detection?
    let detectsData: Detection?
}

extension RecognitionOptions {
    @Sendable static func documents(in image: CGImage, _ options: Self) async throws(DarwinExportsError) -> [String: [RecognizedDocument]] where Level == Never, Detection == Bool {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.customWords = options.words
        request.textRecognitionOptions.useLanguageCorrection = options.usesLanguageCorrection ?? request.textRecognitionOptions.useLanguageCorrection
        request.textRecognitionOptions.minimumTextHeightFraction = options.minimumTextHeightFraction?.value ?? request.textRecognitionOptions.minimumTextHeightFraction
        request.textRecognitionOptions.maximumCandidateCount = options.maximumCandidateCount?.value ?? request.textRecognitionOptions.maximumCandidateCount
        request.barcodeDetectionOptions.enabled = options.detectsBarcodes ?? request.barcodeDetectionOptions.enabled
        let documents = try await options.perform(request) { request, orientation throws(RecognitionError) in
            try await request.documents(in: .image(image), orientation: orientation, detectsData: options.detectsData ?? true)
        }
        return ["documents": documents]
    }

    @Sendable static func lines(in image: CGImage, _ options: Self) async throws(DarwinExportsError) -> [RecognizedLine] where Level == TextLevel, Detection == Never {
        var request = RecognizeTextRequest()
        request.recognitionLevel =
            switch options.level {
            case .accurate: .accurate
            case .fast: .fast
            case nil: request.recognitionLevel
            }
        request.customWords = options.words
        request.usesLanguageCorrection = options.usesLanguageCorrection ?? request.usesLanguageCorrection
        request.minimumTextHeightFraction = options.minimumTextHeightFraction?.value ?? request.minimumTextHeightFraction
        return try await options.perform(request) { request, orientation throws(RecognitionError) in
            try await request.lines(in: .image(image), orientation: orientation, maximumCandidateCount: options.maximumCandidateCount?.value ?? 1)
        }
    }

    private func perform<Request: TextRecognitionRequest, Outcome>(
        _ request: consuming Request, _ recognize: (Request, CGImagePropertyOrientation?) async throws(RecognitionError) -> Outcome
    ) async throws(DarwinExportsError) -> Outcome {
        try DarwinExportsError.checkCancellation()
        request.regionOfInterest = regionOfInterest?.rect ?? request.regionOfInterest
        let configured =
            switch request.preferLanguages(languages.map(Locale.Language.init(identifier:)), detectingLanguage: automaticallyDetectsLanguage) {
            case []: request
            case let unsupported: throw DarwinExportsError.unsupported(unsupported.map(\.minimalIdentifier))
            }
        do throws(RecognitionError) { return try await recognize(configured, orientation.flatMap { CGImagePropertyOrientation(rawValue: $0.value) }) } catch { throw DarwinExportsError(error) }
    }
}

private final class RecognitionJob: Sendable {
    private let response = Deferred<String?, Never>()
    private let task: Task<Void, Never>

    init<Options: Decodable & Sendable, Outcome: Encodable & Sendable>(
        _ image: CGImage, _ options: UnsafePointer<UInt8>?, _ count: Int, _ recognize: @escaping @Sendable (CGImage, Options) async throws(DarwinExportsError) -> Outcome,
        completion: FileDescriptor? = nil
    ) {
        let json = unsafe count > 0 && options != nil ? Data(buffer: UnsafeBufferPointer(start: options, count: count)) : Data()
        task = Task.detached(executorPreference: recognitionQueue, priority: Task.currentPriority) { [response] in
            let outcome = await Result { () async throws(DarwinExportsError) -> Outcome in
                try DarwinExportsError.checkCancellation()
                return try await recognize(image, Self.decoded(json))
            }
            response.resolve(Self.encoded(Task.isCancelled ? .failure(.cancelled) : outcome))
            try? completion?.close()
        }
    }

    deinit { task.cancel() }

    func copyResult(to result: UnsafeMutablePointer<CFString?>, waiting: Bool = false) -> RecognitionStatus {
        let answer: Result<String?, Never>? = waiting ? response.wait() : response.result
        let (status, value): (RecognitionStatus, CFString?) =
            switch answer {
            case nil: (.pending, nil)
            case .success(nil)?: (.failed, nil)
            case .success(let text?)?: (.ready, text as CFString)
            }
        unsafe result.initialize(to: value)
        return status
    }

    private static func decoded<Options: Decodable>(_ json: Data) throws(DarwinExportsError) -> Options {
        do {
            _ = try UTF8Span(validating: json.span)
            return switch json.firstIndex(of: 0) {
            case nil: try JSONDecoder().decode(Options.self, from: json)
            case let index?: throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Unescaped NUL at byte \(index)"))
            }
        } catch { throw .malformed(error as? DecodingError ?? .dataCorrupted(.init(codingPath: [], debugDescription: "Options must be UTF-8 JSON", underlyingError: error))) }
    }

    private static func encoded(_ outcome: Result<some Encodable & Sendable, DarwinExportsError>) -> String? {
        let encoder = JSONEncoder()
        do { return String(decoding: try encoder.encode(EncodedResult(outcome)), as: UTF8.self) } catch {
            let refusal = error as? EncodingError ?? .invalidValue(outcome, .init(codingPath: [], debugDescription: "", underlyingError: error))
            let failure = Result<Never, DarwinExportsError>.failure(.encoding(refusal))
            return try? String(decoding: encoder.encode(EncodedResult(failure)), as: UTF8.self)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

@c(darwin_vision_document_recognize) @implementation public func recognizeDocument(
    in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, result: UnsafeMutablePointer<CFString?>
) -> RecognitionStatus { unsafe RecognitionJob(image, options, count, RecognitionOptions.documents).copyResult(to: result, waiting: true) }

@c(darwin_vision_text_recognize) @implementation public func recognizeText(in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus
{ unsafe RecognitionJob(image, options, count, RecognitionOptions.lines).copyResult(to: result, waiting: true) }

@c(darwin_vision_document_start) @implementation public func startDocumentRecognition(
    in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, completion: UnsafeMutablePointer<CInt>
) -> OpaquePointer? { unsafe startRecognition(image, options, count, completion: completion, RecognitionOptions.documents) }

@c(darwin_vision_text_start) @implementation public func startTextRecognition(in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, completion: UnsafeMutablePointer<CInt>) -> OpaquePointer? {
    unsafe startRecognition(image, options, count, completion: completion, RecognitionOptions.lines)
}

@c(darwin_vision_request_copy_result) @implementation public func copyRecognitionResult(of request: OpaquePointer, to result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus {
    unsafe Unmanaged<RecognitionJob>.fromOpaque(UnsafeRawPointer(request)).takeUnretainedValue().copyResult(to: result)
}

@c(darwin_vision_request_close) @implementation public func closeRecognition(_ request: OpaquePointer) { unsafe Unmanaged<RecognitionJob>.fromOpaque(UnsafeRawPointer(request)).release() }

private func startRecognition<Options: Decodable & Sendable, Outcome: Encodable & Sendable>(
    _ image: CGImage, _ options: UnsafePointer<UInt8>?, _ count: Int, completion: UnsafeMutablePointer<CInt>,
    _ recognize: @escaping @Sendable (CGImage, Options) async throws(DarwinExportsError) -> Outcome
) -> OpaquePointer? {
    do throws(Errno) {
        let (reader, writer) = try FileDescriptor.pipe(options: [.closeOnFork, .closeOnExec])
        unsafe completion.initialize(to: reader.rawValue)
        return unsafe OpaquePointer(Unmanaged.passRetained(RecognitionJob(image, options, count, recognize, completion: writer)).toOpaque())
    } catch {
        unsafe completion.initialize(to: -1)
        errno = error.rawValue
        return nil
    }
}
