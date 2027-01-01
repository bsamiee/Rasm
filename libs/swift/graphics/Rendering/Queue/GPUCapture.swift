internal import Encoding
public import Foundation
@unsafe @preconcurrency internal import Metal
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

private let captureReserved = Atomic(false)

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FrameRing {
    public func captured<Value>(to url: URL, _ body: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        try RenderingError.require(!captureReserved.exchange(true, ordering: .acquiring), .captureFailed(NSError(domain: MTLCaptureErrorDomain, code: MTLCaptureError.alreadyCapturing.rawValue)))
        let descriptor = MTLCaptureDescriptor()
        descriptor.captureObject = commandQueue
        descriptor.destination = .gpuTraceDocument
        descriptor.outputURL = url
        do throws(RenderingError) { try RenderingError.bridging(as: RenderingError.captureFailed) { try MTLCaptureManager.shared().startCapture(with: descriptor) } } catch {
            captureReserved.store(false, ordering: .releasing)
            throw error
        }
        let outcome = await Result(catching: body)
        let retirement = Task { [self] () async -> Result<Void, RenderingError> in
            defer {
                let manager = MTLCaptureManager.shared()
                (manager.isCapturing ? manager.stopCapture : nil)?()
                captureReserved.store(false, ordering: .releasing)
            }
            return await Result { () async throws(RenderingError) in try await waitForRetirement() }
        }
        try await drained()
        try await retirement.value.get()
        return try outcome.get()
    }
}
