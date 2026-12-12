public import Encoding
public import Foundation
public import Metal

// --- [SERVICES] ------------------------------------------------------------------------

public enum GPUCapture: Sendable {
    public static func isCaptureDevice(_ device: any MTLDevice) -> Bool { MTLCaptureManager.shared().isCapturing || device.name.localizedCaseInsensitiveContains("capture") }

    public static func makeWholePassScope(commandQueue: any MTL4CommandQueue, label: String? = nil) -> any MTLCaptureScope {
        let scope = MTLCaptureManager.shared().makeCaptureScope(commandQueue: commandQueue)
        scope.label = label
        return scope
    }

    public static func startTrace(scope: any MTLCaptureScope, outputURL: URL) throws(DomainError<MetalPipelineReason>) {
        let manager = MTLCaptureManager.shared()
        let subject = outputURL.lastPathComponent
        guard manager.supportsDestination(.gpuTraceDocument) else { throw .init(subject: subject, reason: .captureFailed("GPU trace destination unsupported", nil)) }
        let descriptor = MTLCaptureDescriptor()
        descriptor.captureObject = scope
        descriptor.destination = .gpuTraceDocument
        descriptor.outputURL = outputURL
        try DomainError<MetalPipelineReason>.catching(subject: subject, as: { (error: any Error) in .captureFailed(subject, error as NSError) }) { try manager.startCapture(with: descriptor) }
    }

    public static func stopTrace() {
        let manager = MTLCaptureManager.shared()
        if manager.isCapturing { manager.stopCapture() }
    }
}
