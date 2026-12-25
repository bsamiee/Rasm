public import Foundation
public import Metal

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum GPUCapture: Sendable {
    public static func isCaptureDevice(_ device: any MTLDevice) -> Bool { MTLCaptureManager.shared().isCapturing || device.name.localizedCaseInsensitiveContains("capture") }

    public static func makeWholePassScope(commandQueue: any MTL4CommandQueue, label: String? = nil) -> any MTLCaptureScope {
        let scope = MTLCaptureManager.shared().makeCaptureScope(commandQueue: commandQueue)
        scope.label = label
        return scope
    }

    public static func startTrace(scope: any MTLCaptureScope, outputURL: URL) throws(RenderingError) {
        let manager = MTLCaptureManager.shared()
        let destination = MTLCaptureDestination.gpuTraceDocument
        switch manager.supportsDestination(destination) {
        case true: ()
        case false: throw .captureUnsupported(destination)
        }
        let descriptor = MTLCaptureDescriptor()
        descriptor.captureObject = scope
        descriptor.destination = destination
        descriptor.outputURL = outputURL
        try RenderingError.bridging(as: RenderingError.captureFailed) { try manager.startCapture(with: descriptor) }
    }

    public static func stopTrace() {
        let manager = MTLCaptureManager.shared()
        let stop = manager.isCapturing ? manager.stopCapture : nil
        stop?()
    }
}
