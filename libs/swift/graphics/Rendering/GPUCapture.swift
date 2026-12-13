internal import Encoding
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

    public static func startTrace(scope: any MTLCaptureScope, outputURL: URL) throws(MetalPipelineError) {
        let manager = MTLCaptureManager.shared()
        let subject = outputURL.lastPathComponent
        let destination = MTLCaptureDestination.gpuTraceDocument
        switch manager.supportsDestination(destination) ? destination : nil {
        case let supported?:
            let descriptor = MTLCaptureDescriptor()
            descriptor.captureObject = scope
            descriptor.destination = supported
            descriptor.outputURL = outputURL
            try MetalPipelineError.catching(subject: subject, as: { (error: any Error) in .captureFailed(nil, error as NSError) }) { try manager.startCapture(with: descriptor) }
        case nil: throw .init(subject: subject, reason: .captureFailed("GPU trace destination unsupported", nil))
        }
    }

    public static func stopTrace() {
        let manager = MTLCaptureManager.shared()
        let stop = manager.isCapturing ? manager.stopCapture : nil
        stop?()
    }
}
