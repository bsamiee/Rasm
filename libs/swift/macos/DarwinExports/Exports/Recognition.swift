public import CoreFoundation
public import CoreGraphics
public import DarwinExportsABI
internal import Dispatch
internal import Foundation
internal import VisionRecognition
internal import notify
internal import os

// --- [VALUES] --------------------------------------------------------------------------

private let recognitionQueue = DispatchSerialQueue(label: String(reflecting: RecognitionJob.self), qos: .userInitiated)

// --- [TYPES] ---------------------------------------------------------------------------

private struct WireOutcome<Success: Encodable>: Encodable {
    private enum CodingKeys: String, CodingKey { case error = "$error" }

    let result: Result<Success, DarwinExportsError>

    func encode(to encoder: any Encoder) throws(EncodingError) {
        do {
            switch result {
            case .success(let value):
                var container = encoder.singleValueContainer()
                try container.encode(value)
            case .failure(let error):
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(error, forKey: .error)
            }
        } catch { throw error as? EncodingError ?? .invalidValue(self, .init(codingPath: encoder.codingPath, debugDescription: "", underlyingError: error)) }
    }
}

private final class RecognitionJob: Sendable {
    enum State: Sendable {
        case pending
        case ready(String)
        case failed

        func copy(to result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus {
            let (status, value): (RecognitionStatus, CFString?) =
                switch self {
                case .pending: (.pending, nil)
                case .failed: (.failed, nil)
                case .ready(let response): (.ready, response as CFString)
                }
            unsafe result.initialize(to: value)
            return status
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State.pending)
    private let task: Task<Void, Never>

    init(signal: @escaping @Sendable () -> Void, work: @escaping @Sendable () async -> String?) {
        task = Task.detached(executorPreference: recognitionQueue, priority: Task.currentPriority) { [state] in
            let response = await work()
            state.withLock { $0 = response.map(State.ready) ?? .failed }
            signal()
        }
    }

    deinit { task.cancel() }

    var outcome: State { state.withLock { $0 } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func recognitionResponse<Parameters: Decodable & Sendable, Outcome: Encodable & Sendable>(
    to json: Data, image: CGImage, perform: @Sendable (CGImage, RecognitionOptions<Parameters>) async throws(VisionRecognitionError) -> Outcome
) async -> String? {
    let outcome = await Result { () async throws(DarwinExportsError) -> Outcome in
        let decoded: RecognitionOptions<Parameters> = try DarwinExportsError.catching(as: DarwinExportsError.malformed) { () throws(DecodingError) in
            switch Result(catching: { _ = try UTF8Span(validating: json.span) }) {
            case .success where !json.contains(0):
                do { return try JSONDecoder().decode(RecognitionOptions<Parameters>.self, from: json) } catch {
                    throw error as? DecodingError ?? .dataCorrupted(.init(codingPath: [], debugDescription: "", underlyingError: error))
                }
            default: throw .dataCorrupted(.init(codingPath: [], debugDescription: "Options are not UTF-8 text without NUL bytes"))
            }
        }
        return try await DarwinExportsError.catching(as: DarwinExportsError.init) { () async throws(VisionRecognitionError) in try await perform(image, decoded) }
    }
    let encoder = JSONEncoder()
    let encode = { (outcome: Result<Outcome, DarwinExportsError>) -> Result<Data, DarwinExportsError> in
        Result { () throws(DarwinExportsError) -> Data in
            try DarwinExportsError.catching(as: DarwinExportsError.encoding) { () throws(EncodingError) in
                do { return try encoder.encode(WireOutcome(result: outcome)) } catch {
                    throw error as? EncodingError ?? .invalidValue(outcome, .init(codingPath: [], debugDescription: "", underlyingError: error))
                }
            }
        }
    }
    return switch encode(outcome).flatMapError({ error in encode(.failure(error)) }) {
    case .success(let data): String(decoding: data, as: UTF8.self)
    case .failure: nil
    }
}

private func exportRecognition<Parameters: Decodable & Sendable, Outcome: Encodable & Sendable>(
    _ image: CGImage, _ options: UnsafeBufferPointer<UInt8>, result: UnsafeMutablePointer<CFString?>,
    perform: @escaping @Sendable (CGImage, RecognitionOptions<Parameters>) async throws(VisionRecognitionError) -> Outcome
) -> RecognitionStatus {
    let json = unsafe Data(options)
    let ready = DispatchSemaphore(value: 0)
    let job = RecognitionJob(signal: { _ = ready.signal() }, work: { await recognitionResponse(to: json, image: image, perform: perform) })
    ready.wait()
    return unsafe job.outcome.copy(to: result)
}

private func startRecognition<Parameters: Decodable & Sendable, Outcome: Encodable & Sendable>(
    _ image: CGImage, _ options: UnsafeBufferPointer<UInt8>, notification: UnsafePointer<CChar>,
    perform: @escaping @Sendable (CGImage, RecognitionOptions<Parameters>) async throws(VisionRecognitionError) -> Outcome
) -> OpaquePointer? {
    switch unsafe String(validatingCString: notification) {
    case let name? where !name.isEmpty:
        let json = unsafe Data(options)
        let job = RecognitionJob(signal: { _ = unsafe notify_post(name) }, work: { await recognitionResponse(to: json, image: image, perform: perform) })
        return unsafe OpaquePointer(Unmanaged.passRetained(job).toOpaque())
    default: return nil
    }
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@c(darwin_vision_document_recognize) @implementation public func recognizeDocument(
    in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, result: UnsafeMutablePointer<CFString?>
) -> RecognitionStatus { unsafe exportRecognition(image, UnsafeBufferPointer(start: options, count: count), result: result, perform: VisionRecognizer.recognizeDocuments) }

@c(darwin_vision_text_recognize) @implementation public func recognizeText(in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus
{ unsafe exportRecognition(image, UnsafeBufferPointer(start: options, count: count), result: result, perform: VisionRecognizer.recognizeText) }

@c(darwin_vision_document_start) @implementation public func startDocumentRecognition(
    in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, notification: UnsafePointer<CChar>
) -> OpaquePointer? { unsafe startRecognition(image, UnsafeBufferPointer(start: options, count: count), notification: notification, perform: VisionRecognizer.recognizeDocuments) }

@c(darwin_vision_text_start) @implementation public func startTextRecognition(in image: CGImage, options: UnsafePointer<UInt8>?, count: Int, notification: UnsafePointer<CChar>) -> OpaquePointer? {
    unsafe startRecognition(image, UnsafeBufferPointer(start: options, count: count), notification: notification, perform: VisionRecognizer.recognizeText)
}

@c(darwin_vision_request_copy_result) @implementation public func copyRecognitionResult(of request: OpaquePointer, to result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus {
    unsafe Unmanaged<RecognitionJob>.fromOpaque(UnsafeRawPointer(request)).takeUnretainedValue().outcome.copy(to: result)
}

@c(darwin_vision_request_close) @implementation public func closeRecognition(_ request: OpaquePointer) { unsafe Unmanaged<RecognitionJob>.fromOpaque(UnsafeRawPointer(request)).release() }
