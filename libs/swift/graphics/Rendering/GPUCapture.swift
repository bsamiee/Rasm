public import Foundation
internal import Metal

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLDevice { var isCaptured: Bool { String(describing: type(of: self)).hasPrefix("Capture") } }

extension FrameRing {
    public func captured<Value>(to url: URL, _ body: () async throws(RenderingError) -> Value) async throws(RenderingError) -> Value {
        let manager = MTLCaptureManager.shared()
        let descriptor = MTLCaptureDescriptor()
        descriptor.captureObject = commandQueue
        descriptor.destination = .gpuTraceDocument
        descriptor.outputURL = url
        try RenderingError.bridging(as: RenderingError.captureFailed) { try manager.startCapture(with: descriptor) }
        defer { manager.stopCapture() }
        let outcome = await Result { () async throws(RenderingError) in try await body() }
        try await drained()
        return try outcome.get()
    }
}
