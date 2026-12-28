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
        let decoded = try decoder.singleValueContainer().decode(Value.self)
        value =
            switch (Value(exactly: lower), Value(exactly: upper)) {
            case (let lower?, let upper?) where lower <= decoded && decoded <= upper: decoded
            case (_, _): throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "\(decoded) lies outside \(lower)...\(upper)"))
            }
    }
}

private enum TextLevel: String, Decodable, Sendable {
    case accurate = "Accurate"
    case fast = "Fast"
}

private struct RecognitionOptions<Level: Decodable & Sendable, Detection: Decodable & Sendable>: Decodable, Sendable {
    struct Region: Decodable, Sendable {
        private enum CodingKeys: CodingKey {
            case x
            case y
            case width
            case height
        }

        let rect: NormalizedRect

        init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let (x, y) = try (fields.decode(Double.self, forKey: .x), fields.decode(Double.self, forKey: .y))
            let (width, height) = try (fields.decode(Double.self, forKey: .width), fields.decode(Double.self, forKey: .height))
            rect =
                switch x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= 1 && y + height <= 1 {
                case true: NormalizedRect(x: x, y: y, width: width, height: height).verticallyFlipped()
                case false: throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Region lies outside the unit square"))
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

    private func perform<Request: TextRecognitionRequest, Outcome>(
        _ request: consuming Request, _ recognize: (Request, CGImagePropertyOrientation?) async throws(RecognitionError) -> Outcome
    ) async throws(DarwinExportsError) -> Outcome {
        request.regionOfInterest = regionOfInterest?.rect ?? request.regionOfInterest
        let unsupported = request.preferLanguages(languages.map(Locale.Language.init(identifier:)), detectingLanguage: automaticallyDetectsLanguage)
        let configured =
            switch unsupported {
            case []: request
            default: throw DarwinExportsError.unsupported(unsupported.map(\.minimalIdentifier))
            }
        do throws(RecognitionError) { return try await recognize(configured, orientation.flatMap { CGImagePropertyOrientation(rawValue: $0.value) }) } catch { throw DarwinExportsError(error) }
    }
}

private final class RecognitionJob: Sendable {
    private let response = Deferred<String?, Never>()
    private let task: Task<Void, Never>

    init<Options: Decodable & Sendable, Outcome: Encodable & Sendable>(
        _ image: CGImage, _ options: UnsafeBufferPointer<UInt8>, _ recognize: @escaping @Sendable (CGImage, Options) async throws(DarwinExportsError) -> Outcome, completion: FileDescriptor? = nil
    ) {
        let json = unsafe Data(options)
        task = Task.detached(executorPreference: recognitionQueue, priority: Task.currentPriority) { [response] in
            let outcome = await Result { () async throws(DarwinExportsError) in try await recognize(image, Self.decoded(json)) }
            response.resolve(Self.encoded(Task.isCancelled ? .failure(.cancelled) : outcome))
            try? completion?.close()
        }
    }

    deinit { task.cancel() }

    private static func decoded<Options: Decodable>(_ json: Data) throws(DarwinExportsError) -> Options {
        do {
            try Task.checkCancellation()
            let bytes = try UTF8Span(validating: json.span)
            return switch bytes.isEmpty || json.contains(0) {
            case true: throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Empty input and unescaped NUL are invalid in JSON"))
            case false: try JSONDecoder().decode(Options.self, from: json)
            }
        } catch is CancellationError { throw .cancelled } catch {
            throw .malformed(error as? DecodingError ?? .dataCorrupted(.init(codingPath: [], debugDescription: "Options must be UTF-8 JSON", underlyingError: error)))
        }
    }

    private static func encoded(_ outcome: Result<some Encodable & Sendable, DarwinExportsError>) -> String? {
        let encoder = JSONEncoder()
        do { return String(decoding: try encoder.encode(EncodedResult(outcome)), as: UTF8.self) } catch {
            let refusal = error as? EncodingError ?? .invalidValue(outcome, .init(codingPath: [], debugDescription: "", underlyingError: error))
            return try? String(decoding: encoder.encode(EncodedResult(Result<Never?, DarwinExportsError>.failure(.encoding(refusal)))), as: UTF8.self)
        }
    }

    func copyResult(to result: UnsafeMutablePointer<CFString?>, waiting: Bool = false) -> RecognitionStatus {
        let answer: Result<String?, Never>? = waiting || response.isResolved ? response.wait() : nil
        let (status, value): (RecognitionStatus, CFString?) =
            switch answer {
            case nil: (.pending, nil)
            case .success(nil)?: (.failed, nil)
            case .success(let text?)?: (.ready, text as CFString)
            }
        unsafe result.initialize(to: value)
        return status
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func startRecognition<Options: Decodable & Sendable, Outcome: Encodable & Sendable>(
    _ image: CGImage, _ options: UnsafeBufferPointer<UInt8>, completion: UnsafeMutablePointer<CInt>,
    _ recognize: @escaping @Sendable (CGImage, Options) async throws(DarwinExportsError) -> Outcome
) -> OpaquePointer? {
    do throws(Errno) {
        let (reader, writer) = try FileDescriptor.pipe(options: [.closeOnFork, .closeOnExec])
        unsafe completion.initialize(to: reader.rawValue)
        return unsafe OpaquePointer(Unmanaged.passRetained(RecognitionJob(image, options, recognize, completion: writer)).toOpaque())
    } catch {
        unsafe completion.initialize(to: -1)
        errno = error.rawValue
        return nil
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@c(darwin_vision_document_recognize) @implementation public func recognizeDocument(
    in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, result: UnsafeMutablePointer<CFString?>
) -> RecognitionStatus { unsafe RecognitionJob(image, UnsafeBufferPointer(start: options, count: count), RecognitionOptions.documents).copyResult(to: result, waiting: true) }

@c(darwin_vision_text_recognize) @implementation public func recognizeText(in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus
{ unsafe RecognitionJob(image, UnsafeBufferPointer(start: options, count: count), RecognitionOptions.lines).copyResult(to: result, waiting: true) }

@c(darwin_vision_document_start) @implementation public func startDocumentRecognition(
    in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, completion: UnsafeMutablePointer<CInt>
) -> OpaquePointer? { unsafe startRecognition(image, UnsafeBufferPointer(start: options, count: count), completion: completion, RecognitionOptions.documents) }

@c(darwin_vision_text_start) @implementation public func startTextRecognition(in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, completion: UnsafeMutablePointer<CInt>) -> OpaquePointer? {
    unsafe startRecognition(image, UnsafeBufferPointer(start: options, count: count), completion: completion, RecognitionOptions.lines)
}

@c(darwin_vision_request_copy_result) @implementation public func copyRecognitionResult(of request: OpaquePointer, to result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus {
    unsafe Unmanaged<RecognitionJob>.fromOpaque(UnsafeRawPointer(request)).takeUnretainedValue().copyResult(to: result)
}

@c(darwin_vision_request_close) @implementation public func closeRecognition(_ request: OpaquePointer) { unsafe Unmanaged<RecognitionJob>.fromOpaque(UnsafeRawPointer(request)).release() }
