public import IOSurface
internal import MediaAccessibility
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct FlashDimming: ~Copyable, ~Sendable {
    private let processor = MAFlashingLightsProcessor()

    public init() {}

    public func accepts(_ frame: IOSurfaceRef) -> Bool { processor.canProcessSurface(frame) }

    public mutating func dim(_ frame: IOSurfaceRef, into target: IOSurfaceRef, shownAt time: Double) throws(RenderingError) -> (shown: IOSurfaceRef, intensity: Float, dimming: Float) {
        try RenderingError.require(time.isFinite && IOSurfaceGetPixelFormat(frame) == IOSurfaceGetPixelFormat(target), .parameters)
        try RenderingError.require(IOSurfaceGetWidth(frame) == IOSurfaceGetWidth(target) && IOSurfaceGetHeight(frame) == IOSurfaceGetHeight(target), .matchingExtent)
        try RenderingError.require(IOSurfaceGetID(frame) != IOSurfaceGetID(target), .disjointStorage)
        var dimmed = target
        let result = processor.processSurface(frame, outSurface: &dimmed, timestamp: time)
        return (result.surfaceProcessed ? dimmed : frame, result.intensityLevel / 100, result.mitigationLevel / 100)
    }
}
