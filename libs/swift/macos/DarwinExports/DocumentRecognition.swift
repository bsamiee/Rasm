public import CoreFoundation
public import CoreGraphics
public import DarwinExportsABI
internal import Dispatch
internal import Foundation
internal import VisionRecognition
internal import notify
internal import os

// --- [MODELS] --------------------------------------------------------------------------

private enum WireOutcome<Success: Encodable>: Encodable {
    case success(Success)
    case failure(DarwinExportsError)

    private enum CodingKeys: String, CodingKey { case error = "$error" }

    init(_ result: Result<Success, DarwinExportsError>) {
        self =
            switch result {
            case .success(let value): .success(value)
            case .failure(let error): .failure(error)
            }
    }

    func encode(to encoder: any Encoder) throws(EncodingError) {
        do {
            switch self {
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

// --- [SERVICES] ------------------------------------------------------------------------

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
            unsafe result.pointee = value
            return status
        }
    }

    private let state = OSAllocatedUnfairLock(initialState: State.pending)
    private let task: Task<Void, Never>
    var outcome: State { state.withLock { $0 } }

    init(signal: @escaping @Sendable () -> Void, work: @escaping @Sendable () async -> String?) {
        task = Task.detached(executorPreference: recognitionQueue, priority: Task.currentPriority) { [state] in
            let response = await work()
            state.withLock { $0 = response.map(State.ready) ?? .failed }
            signal()
        }
    }

    deinit { task.cancel() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private func recognitionResponse<Parameters: Decodable & Sendable, Outcome: Encodable & Sendable>(
    to json: Data, image: CGImage, perform: @Sendable (CGImage, RecognitionOptions<Parameters>) async throws(VisionRecognitionError) -> Outcome
) async -> String? {
    let outcome = await Result { () async throws(DarwinExportsError) -> Outcome in
        let decoded: RecognitionOptions<Parameters> = try DarwinExportsError.catching(as: DarwinExportsError.malformed) { () throws(DecodingError) in
            switch String(validating: json, as: UTF8.self) {
            case let text? where !text.utf8.contains(0):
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
                do { return try encoder.encode(WireOutcome(outcome)) } catch {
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
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, result: UnsafeMutablePointer<CFString?>,
    perform: @escaping @Sendable (CGImage, RecognitionOptions<Parameters>) async throws(VisionRecognitionError) -> Outcome
) -> RecognitionStatus {
    let json = unsafe Data(bytes: options, count: max(0, optionsCount))
    let ready = DispatchSemaphore(value: 0)
    let job = RecognitionJob(signal: { _ = ready.signal() }, work: { await recognitionResponse(to: json, image: image, perform: perform) })
    ready.wait()
    return unsafe job.outcome.copy(to: result)
}

private func startRecognition<Parameters: Decodable & Sendable, Outcome: Encodable & Sendable>(
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, notification: UnsafePointer<CChar>,
    perform: @escaping @Sendable (CGImage, RecognitionOptions<Parameters>) async throws(VisionRecognitionError) -> Outcome
) -> OpaquePointer? {
    switch unsafe String(validatingCString: notification) {
    case let name? where !name.isEmpty:
        let json = unsafe Data(bytes: options, count: max(0, optionsCount))
        let job = RecognitionJob(signal: { _ = unsafe notify_post(name) }, work: { await recognitionResponse(to: json, image: image, perform: perform) })
        return unsafe OpaquePointer(Unmanaged.passRetained(job).toOpaque())
    default: return nil
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private let recognitionQueue = DispatchSerialQueue(label: String(reflecting: RecognitionJob.self), qos: .userInitiated)

@_cdecl("darwin_vision_document_recognize") @implementation public func recognizeDocument(
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, _ result: UnsafeMutablePointer<CFString?>
) -> RecognitionStatus { unsafe exportRecognition(image, options, optionsCount, result: result, perform: VisionRecognizer.recognizeDocuments) }

@_cdecl("darwin_vision_text_recognize") @implementation public func recognizeText(
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, _ result: UnsafeMutablePointer<CFString?>
) -> RecognitionStatus { unsafe exportRecognition(image, options, optionsCount, result: result, perform: VisionRecognizer.recognizeText) }

@_cdecl("darwin_vision_document_start") @implementation public func startDocumentRecognition(
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, _ notification: UnsafePointer<CChar>
) -> OpaquePointer? { unsafe startRecognition(image, options, optionsCount, notification: notification, perform: VisionRecognizer.recognizeDocuments) }

@_cdecl("darwin_vision_text_start") @implementation public func startTextRecognition(
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, _ notification: UnsafePointer<CChar>
) -> OpaquePointer? { unsafe startRecognition(image, options, optionsCount, notification: notification, perform: VisionRecognizer.recognizeText) }

@_cdecl("darwin_vision_request_copy_result") @implementation public func copyRecognitionResult(_ job: OpaquePointer, _ result: UnsafeMutablePointer<CFString?>) -> RecognitionStatus {
    let held = unsafe Unmanaged<RecognitionJob>.fromOpaque(UnsafeRawPointer(job)).takeUnretainedValue()
    return unsafe held.outcome.copy(to: result)
}

@c(darwin_vision_request_close) @implementation public func closeRecognition(_ job: OpaquePointer) { unsafe Unmanaged<RecognitionJob>.fromOpaque(UnsafeRawPointer(job)).release() }
