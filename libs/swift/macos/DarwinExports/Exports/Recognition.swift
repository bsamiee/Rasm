internal import Concurrency
public import CoreFoundation
public import CoreGraphics
internal import Darwin
public import DarwinExportsABI
internal import Dispatch
internal import Encoding
internal import Foundation
internal import ImageIO
internal import Synchronization
internal import System
internal import Vision
internal import VisionRecognition
internal import os

// --- [TYPES] ---------------------------------------------------------------------------

@DomainError enum DarwinExportsError: CancellableError, RepresentativeError {
    case malformed(DecodingError)
    case unsupported([String])
    case cancelled
    case vision(NSError)
    case encoding(EncodingError)

    init(_ error: RecognitionError) {
        self =
            switch error {
            case .cancelled: .cancelled
            case .decodeFailed: .vision(error as NSError)
            case .vision(let failure): .vision(failure)
            }
    }
}

private enum TextLevel: String, Decodable, Sendable {
    case accurate = "Accurate"
    case fast = "Fast"
}

private struct RecognitionOptions<Level: Decodable & Sendable, Detection: Decodable & Sendable, Symbologies: Decodable & Sendable>: Decodable, Sendable {
    private struct Region: Decodable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    private enum Key: CodingKey {
        case languages
        case words
        case automaticallyDetectsLanguage
        case usesLanguageCorrection
        case regionOfInterest
        case orientation
        case level
        case minimumTextHeightFraction
        case maximumCandidateCount
        case detectsBarcodes
        case barcodeSymbologies
        case coalesceCompositeSymbologies
        case detectsData
    }

    let languages: [String]
    let words: [String]
    let automaticallyDetectsLanguage: Bool?
    let usesLanguageCorrection: Bool?
    let regionOfInterest: NormalizedRect?
    let orientation: CGImagePropertyOrientation?
    let level: Level?
    let minimumTextHeightFraction: Float?
    let maximumCandidateCount: Int?
    let detectsBarcodes: Detection?
    let barcodeSymbologies: Symbologies?
    let coalesceCompositeSymbologies: Detection?
    let detectsData: Detection?

    init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: Key.self)
        func number<Value: Comparable & Decodable>(_ key: Key, within range: ClosedRange<Value>) throws(any Error) -> Value? {
            try fields.contains(key) && !fields.decodeNil(forKey: key) ? fields.superDecoder(forKey: key).decode(within: range) : nil
        }
        languages = try fields.decode(forKey: .languages)
        words = try fields.decode(forKey: .words)
        automaticallyDetectsLanguage = try fields.decodeIfPresent(Bool.self, forKey: .automaticallyDetectsLanguage)
        usesLanguageCorrection = try fields.decodeIfPresent(Bool.self, forKey: .usesLanguageCorrection)
        regionOfInterest = try fields.decodeIfPresent(Region.self, forKey: .regionOfInterest).map { bounds in
            let frame = CGRect(x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height)
            let image = NormalizedRect.fullImage.cgRect
            try DecodingError.require(
                bounds.width > 0 && bounds.height > 0 && image.contains(frame.origin) && image.contains(frame),
                .dataCorruptedError(forKey: .regionOfInterest, in: fields, debugDescription: "Region lies outside the unit square"))
            return NormalizedRect(normalizedRect: frame).verticallyFlipped()
        }
        orientation = try fields.decodeIfPresent(CGImagePropertyOrientation.RawValue.self, forKey: .orientation).map { raw in
            try DecodingError.require(CGImagePropertyOrientation(rawValue: raw), or: .dataCorruptedError(forKey: .orientation, in: fields, debugDescription: "Invalid EXIF orientation \(raw)"))
        }
        level = try fields.decodeIfPresent(Level.self, forKey: .level)
        minimumTextHeightFraction = try number(.minimumTextHeightFraction, within: Double.zero...1).map(Float.init)
        maximumCandidateCount = try number(.maximumCandidateCount, within: RecognizedTextObservation.candidateCountRange)
        detectsBarcodes = try fields.decodeIfPresent(Detection.self, forKey: .detectsBarcodes)
        barcodeSymbologies = try fields.decodeIfPresent(Symbologies.self, forKey: .barcodeSymbologies)
        coalesceCompositeSymbologies = try fields.decodeIfPresent(Detection.self, forKey: .coalesceCompositeSymbologies)
        detectsData = try fields.decodeIfPresent(Detection.self, forKey: .detectsData)
    }
}

extension RecognitionOptions {
    @Sendable static func documents(in image: CGImage, _ options: Self) async throws(DarwinExportsError) -> [String: [RecognizedDocument]]
    where Level == Never, Detection == Bool, Symbologies == [String] {
        var request = RecognizeDocumentsRequest()
        request.textRecognitionOptions.maximumCandidateCount = options.maximumCandidateCount ?? request.textRecognitionOptions.maximumCandidateCount
        request.barcodeDetectionOptions.enabled = options.detectsBarcodes ?? request.barcodeDetectionOptions.enabled
        request.barcodeDetectionOptions.coalesceCompositeSymbologies = options.coalesceCompositeSymbologies ?? request.barcodeDetectionOptions.coalesceCompositeSymbologies
        let unsupported = request.selectSymbologies(options.barcodeSymbologies ?? [])
        let documents = try await options.perform(request, unsupportedSymbologies: unsupported) { request, orientation throws(RecognitionError) in
            try await request.documents(in: .image(image), orientation: orientation, detectsData: options.detectsData ?? true)
        }
        return ["documents": documents]
    }

    @Sendable static func lines(in image: CGImage, _ options: Self) async throws(DarwinExportsError) -> [RecognizedLine] where Level == TextLevel, Detection == Never, Symbologies == Never {
        var request = RecognizeTextRequest()
        request.recognitionLevel =
            switch options.level {
            case .accurate: .accurate
            case .fast: .fast
            case nil: request.recognitionLevel
            }
        return try await options.perform(request) { request, orientation throws(RecognitionError) in
            try await request.lines(in: .image(image), orientation: orientation, maximumCandidateCount: options.maximumCandidateCount ?? RecognizedTextObservation.candidateCountRange.lowerBound)
        }
    }

    private func perform<Request: TextRecognitionRequest, Outcome>(
        _ request: consuming Request, unsupportedSymbologies: [String] = [], _ recognize: (Request, CGImagePropertyOrientation?) async throws(RecognitionError) -> Outcome
    ) async throws(DarwinExportsError) -> Outcome {
        request.customWords = words
        request.usesLanguageCorrection = usesLanguageCorrection ?? request.usesLanguageCorrection
        request.minimumTextHeightFraction = minimumTextHeightFraction ?? request.minimumTextHeightFraction
        request.regionOfInterest = regionOfInterest ?? request.regionOfInterest
        let requested = languages.map(Locale.Language.init(identifier:))
        switch request.preferLanguages(requested, detectingLanguage: automaticallyDetectsLanguage) {
        case []: try DarwinExportsError.require(unsupportedSymbologies.isEmpty, .unsupported(unsupportedSymbologies))
        case let unmatched:
            let missing = Set(unmatched)
            let tags = zip(languages, requested).lazy.filter { missing.contains($0.1) }.map { original, language in
                switch language.languageCode {
                case let code? where code != Locale.LanguageCode.unidentified: language.minimalIdentifier
                default: original
                }
            }
            throw .unsupported(tags + unsupportedSymbologies)
        }
        do throws(RecognitionError) { return try await recognize(request, orientation) } catch { throw DarwinExportsError(error) }
    }
}

private final class RecognitionJob: Sendable {
    private static let queue = DispatchConcurrentQueue(label: String(reflecting: RecognitionJob.self))

    private let response = Deferred<Data?, Never>()
    private let text = Mutex<String?>(nil)
    let task: Task<Void, Never>

    init<Options: Decodable & Sendable, Outcome: Encodable & Sendable>(
        _ image: CGImage, _ options: UnsafePointer<UInt8>?, _ count: Int, _ recognize: @escaping @Sendable (CGImage, Options) async throws(DarwinExportsError) -> Outcome,
        completion: FileDescriptor? = nil
    ) {
        let json = unsafe count > 0 && options != nil ? Data(buffer: UnsafeBufferPointer(start: options, count: count)) : Data()
        task = Task.detached(executorPreference: Self.queue, priority: Task.currentPriority) { [weak response] in
            let outcome = await Result { () async throws(DarwinExportsError) -> Outcome in
                try DarwinExportsError.checkCancellation()
                let options: Options = try Self.decoded(json)
                try DarwinExportsError.checkCancellation()
                return try await recognize(image, options)
            }
            response?.resolve(Self.encoded(Task.isCancelled ? .failure(.cancelled) : outcome))
            do { try completion?.close() } catch { Logger().error("Closing the recognition pipe failed (\(error))") }
        }
    }

    deinit { task.cancel() }

    static func start(completion: UnsafeMutablePointer<CInt>, _ make: (FileDescriptor) -> RecognitionJob) -> OpaquePointer? {
        do throws(Errno) {
            let (reader, writer) = try FileDescriptor.pipe(options: [.closeOnFork, .closeOnExec])
            unsafe completion.initialize(to: reader.rawValue)
            return unsafe OpaquePointer(retaining: make(writer))
        } catch {
            unsafe completion.initialize(to: -1)
            errno = error.rawValue
            return nil
        }
    }

    func copyResult(to result: UnsafeMutablePointer<CFString?>, waiting: Bool = false) -> RecognitionStatus {
        unsafe copyResult(to: result, waiting: waiting) { bytes in
            text.withLock { cached in
                let value = cached ?? String(decoding: bytes, as: UTF8.self)
                cached = value
                return value
            } as CFString
        }
    }

    func copyResult<Value: AnyObject>(to result: UnsafeMutablePointer<Value?>, waiting: Bool = false, _ project: (Data) -> Value) -> RecognitionStatus {
        let answer: Result<Data?, Never>? = waiting ? response.wait() : response.result
        let (status, value): (RecognitionStatus, Value?) =
            switch answer {
            case nil: (.pending, nil)
            case .success(nil)?: (.failed, nil)
            case .success(let reply?)?: (.ready, project(reply))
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

    private static func encoded(_ outcome: Result<some Encodable & Sendable, DarwinExportsError>) -> Data? {
        let encoder = JSONEncoder()
        do { return try encoder.encode(EncodedResult(outcome)) } catch {
            let refusal = error as? EncodingError ?? .invalidValue(outcome, .init(codingPath: [], debugDescription: "", underlyingError: error))
            let failure = Result<Never, DarwinExportsError>.failure(.encoding(refusal))
            return try? encoder.encode(EncodedResult(failure))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OpaquePointer { @unsafe fileprivate var recognitionJob: RecognitionJob { unsafe unmanaged(as: RecognitionJob.self).takeUnretainedValue() } }

extension RecognizeDocumentsRequest {
    fileprivate mutating func selectSymbologies(_ names: [String]) -> [String] {
        switch names {
        case []: return []
        default:
            let requested = Set(names)
            let matches = supportedBarcodeSymbologies.filter { requested.contains($0.wireName) }
            barcodeDetectionOptions.symbologies = matches
            return matches.count == requested.count ? [] : names.filter(requested.subtracting(matches.lazy.map(\.wireName)).contains)
        }
    }
}

@c(darwin_vision_document_recognize) @implementation public func recognizeDocument(
    in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, result: UnsafeMutablePointer<CFString?>
) -> RecognitionStatus { unsafe RecognitionJob(image, options, count, RecognitionOptions.documents).copyResult(to: result, waiting: true) }

@c(darwin_vision_text_recognize) @implementation public func recognizeText(in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus
{ unsafe RecognitionJob(image, options, count, RecognitionOptions.lines).copyResult(to: result, waiting: true) }

@c(darwin_vision_document_start) @implementation public func startDocumentRecognition(
    in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, completion: UnsafeMutablePointer<CInt>
) -> OpaquePointer? { unsafe RecognitionJob.start(completion: completion) { writer in unsafe RecognitionJob(image, options, count, RecognitionOptions.documents, completion: writer) } }

@c(darwin_vision_text_start) @implementation public func startTextRecognition(in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, completion: UnsafeMutablePointer<CInt>) -> OpaquePointer? {
    unsafe RecognitionJob.start(completion: completion) { writer in unsafe RecognitionJob(image, options, count, RecognitionOptions.lines, completion: writer) }
}

@c(darwin_vision_request_copy_result) @implementation public func copyRecognitionResult(of request: OpaquePointer, to result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus {
    unsafe request.recognitionJob.copyResult(to: result)
}

@c(darwin_vision_request_copy_data) @implementation public func copyRecognitionData(of request: OpaquePointer, to result: UnsafeMutablePointer<CFData?>) -> RecognitionStatus {
    unsafe request.recognitionJob.copyResult(to: result) { $0 as CFData }
}

@c(darwin_vision_request_cancel) @implementation public func cancelRecognition(_ request: OpaquePointer) { unsafe request.recognitionJob.task.cancel() }

@c(darwin_vision_request_close) @implementation public func closeRecognition(_ request: OpaquePointer?) { unsafe request?.unmanaged(as: RecognitionJob.self).release() }
