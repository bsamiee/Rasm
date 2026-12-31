internal import Encoding
public import Foundation
@unsafe @preconcurrency internal import Metal
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

private final class Capture: Sendable {
    private static let isReserved = Atomic(false)

    init(_ descriptor: MTLCaptureDescriptor) throws(RenderingError) {
        let refusal = NSError(domain: MTLCaptureErrorDomain, code: MTLCaptureError.alreadyCapturing.rawValue)
        try RenderingError.require(!Self.isReserved.exchange(true, ordering: .acquiring), .captureFailed(refusal))
        try Result { () throws(RenderingError) in try RenderingError.bridging(as: RenderingError.captureFailed) { try MTLCaptureManager.shared().startCapture(with: descriptor) } }.mapError { error in
            Self.isReserved.store(false, ordering: .releasing)
            return error
        }.get()
    }

    func end() {
        (MTLCaptureManager.shared().isCapturing ? MTLCaptureManager.shared() : nil)?.stopCapture()
        Self.isReserved.store(false, ordering: .releasing)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice { var isCaptured: Bool { String(describing: type(of: self)).hasPrefix("Capture") } }

extension FrameRing {
    public func captured<Value>(to url: URL, _ body: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        let descriptor = MTLCaptureDescriptor()
        descriptor.captureObject = commandQueue
        descriptor.destination = .gpuTraceDocument
        descriptor.outputURL = url
        let capture = try Capture(descriptor)
        let outcome = await Result(catching: body)
        let retirement = Task { [self] () async -> Result<Void, RenderingError> in
            defer { capture.end() }
            return await Result { () async throws(RenderingError) in try await waitForRetirement() }
        }
        try await drained()
        try await retirement.value.get()
        return try outcome.get()
    }
}
