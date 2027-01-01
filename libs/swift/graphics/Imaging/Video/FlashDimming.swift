public import CoreVideo
internal import Encoding
public import IOSurface
internal import MediaAccessibility
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public struct FlashDimming: ~Copyable, ~Sendable {
    private let processor = MAFlashingLightsProcessor()

    public init() {}

    public static var isSystemEnabled: Bool { MADimFlashingLightsEnabled() }

    public func accepts(_ frame: IOSurfaceRef) -> Bool { processor.canProcessSurface(frame) }

    public func accepts<Frame: CVPixelBufferRepresentable & ~Copyable>(_ frame: borrowing Frame) -> Bool {
        frame.withUnsafeBackingIOSurfaceIfPresent { surface in accepts(IOSurfaceRef(surface)) } ?? false
    }

    public mutating func dim(
        _ frame: CVReadOnlyPixelBuffer, into target: consuming CVMutablePixelBuffer, shownAt time: Double
    ) throws(RenderingError) -> (shown: CVReadOnlyPixelBuffer, intensity: Float, dimming: Float) {
        let levels = frame.withUnsafeBackingIOSurfaceIfPresent { input in
            target.withUnsafeBackingIOSurfaceIfPresent { output in
                Result { () throws(RenderingError) in
                    var dimmed = IOSurfaceRef(output)
                    return try process(IOSurfaceRef(input), into: &dimmed, shownAt: time)
                }
            } ?? .failure(.unmet(.requiredInput))
        }
        let result = try RenderingError.require(levels, or: .unmet(.requiredInput)).get()
        var output = consume target
        output.attachments.removeAll()
        output.attachments.propagate(from: frame.attachments)
        return (result.processed ? CVReadOnlyPixelBuffer(output) : frame, result.intensity, result.dimming)
    }

    public mutating func dim(_ frame: IOSurfaceRef, into target: IOSurfaceRef, shownAt time: Double) throws(RenderingError) -> (shown: IOSurfaceRef, intensity: Float, dimming: Float) {
        var dimmed = target
        let result = try process(frame, into: &dimmed, shownAt: time)
        return (result.processed ? dimmed : frame, result.intensity, result.dimming)
    }

    private mutating func process(_ frame: IOSurfaceRef, into target: inout IOSurfaceRef, shownAt time: Double) throws(RenderingError) -> (processed: Bool, intensity: Float, dimming: Float) {
        try RenderingError.require(time.isFinite && IOSurfaceGetPixelFormat(frame) == IOSurfaceGetPixelFormat(target), .parameters)
        try RenderingError.require(IOSurfaceGetWidth(frame) == IOSurfaceGetWidth(target) && IOSurfaceGetHeight(frame) == IOSurfaceGetHeight(target), .matchingExtent)
        try RenderingError.require(IOSurfaceGetID(frame) != IOSurfaceGetID(target), .disjointStorage)
        let result = processor.processSurface(frame, outSurface: &target, timestamp: time)
        return (result.surfaceProcessed, result.intensityLevel / 100, result.mitigationLevel / 100)
    }
}
