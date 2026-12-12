public import Errors
public import Foundation
public import Metal

// --- [SERVICES] ------------------------------------------------------------------------

public enum GPUCapture: Sendable {
    public static func isCaptureDevice(_ device: any MTLDevice) -> Bool { MTLCaptureManager.shared().isCapturing || device.name.localizedCaseInsensitiveContains("capture") }

    public static func makeWholePassScope(commandQueue: any MTL4CommandQueue, label: String? = nil) -> any MTLCaptureScope {
        let scope = MTLCaptureManager.shared().makeCaptureScope(commandQueue: commandQueue)
        if let label { scope.label = label }
        return scope
    }

    public static func startTrace(scope: any MTLCaptureScope, outputURL: URL) throws(DomainError<MetalPipelineReason>) {
        let manager = MTLCaptureManager.shared()
        guard manager.supportsDestination(.gpuTraceDocument) else { throw .init(subject: outputURL.lastPathComponent, reason: .captureFailed("GPU trace destination unsupported", nil)) }
        let descriptor = MTLCaptureDescriptor()
        descriptor.captureObject = scope
        descriptor.destination = .gpuTraceDocument
        descriptor.outputURL = outputURL
        try DomainError<MetalPipelineReason>.catching(subject: outputURL.lastPathComponent, as: { (error: any Error) in .captureFailed(outputURL.lastPathComponent, error as NSError) }) {
            try manager.startCapture(with: descriptor)
        }
    }

    public static func stopTrace() {
        let manager = MTLCaptureManager.shared()
        if manager.isCapturing { manager.stopCapture() }
    }
}
