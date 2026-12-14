public import CoreFoundation
public import CoreGraphics
public import DarwinExportsABI
internal import Dispatch
internal import Foundation
internal import Synchronization
internal import VisionRecognition
internal import notify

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

private final class BlockingSlot<Value: Sendable>: Sendable {
    private enum State {
        case pending
        case delivered(Value)
        case consumed
    }

    private let ready = DispatchSemaphore(value: 0)
    private let state = Mutex<State>(.pending)

    private init() {}

    @available(*, noasync, message: "Use a Swift continuation from asynchronous code") static func wait(_ start: (_ deliver: @escaping @Sendable (Value) -> Void) -> Void) -> Value {
        let slot = BlockingSlot<Value>()
        start(slot.deliver)
        slot.ready.wait()
        return slot.state.withLock { held in
            switch exchange(&held, with: .consumed) {
            case .delivered(let value): value
            case .pending, .consumed: preconditionFailure("The callback signaled without delivering a value")
            }
        }
    }

    private func deliver(_ delivered: Value) {
        let signal = state.withLock { held -> DispatchSemaphore? in
            switch held {
            case .pending:
                held = .delivered(delivered)
                return ready
            case .delivered, .consumed: return nil
            }
        }
        _ = signal?.signal()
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
            unsafe result.pointee = value
            return status
        }
    }

    private final class Completion: Sendable {
        let state = Mutex<State>(.pending)
        let notification: String

        init(notification: String) { self.notification = notification }

        func publish(_ response: String?) {
            state.withLock { $0 = response.map(State.ready) ?? .failed }
            _ = unsafe notify_post(notification)
        }
    }

    private let completion: Completion
    private let task: Task<Void, Never>
    var outcome: State { completion.state.withLock { $0 } }

    init(notification: String, work: @escaping @Sendable () async -> String?) {
        let completion = Completion(notification: notification)
        self.completion = completion
        task = Task.detached(executorPreference: recognitionQueue) { completion.publish(await work()) }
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
    let response = BlockingSlot<String?>.wait { deliver in Task.detached(executorPreference: recognitionQueue) { deliver(await recognitionResponse(to: json, image: image, perform: perform)) } }
    return unsafe (response.map(RecognitionJob.State.ready) ?? .failed).copy(to: result)
}

private func startRecognition<Parameters: Decodable & Sendable, Outcome: Encodable & Sendable>(
    _ image: CGImage, _ options: UnsafePointer<UInt8>, _ optionsCount: Int, notification: UnsafePointer<CChar>,
    perform: @escaping @Sendable (CGImage, RecognitionOptions<Parameters>) async throws(VisionRecognitionError) -> Outcome
) -> OpaquePointer? {
    switch unsafe String(validatingCString: notification) {
    case let name? where !name.isEmpty:
        let json = unsafe Data(bytes: options, count: max(0, optionsCount))
        let job = RecognitionJob(notification: name) { await recognitionResponse(to: json, image: image, perform: perform) }
        return unsafe OpaquePointer(Unmanaged.passRetained(job).toOpaque())
    default: return nil
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private let recognitionQueue = DispatchSerialQueue(label: "DarwinExports.recognition")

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
