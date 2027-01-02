internal import AccessibilityControl
internal import Algorithms
public import AppKit
public import CoreGraphics
internal import Desktop
internal import Encoding
internal import Interface
public import MacOSSPI
internal import MemberwiseInit
public import QuartzCore

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) @MainActor public final class OverlaySurface {
    public nonisolated static let capabilities = Set([CACapability.windowMove, .layerRim, .layerContext, .sdfLayer, .backdrop, .backdropLuma].filter(\.isAvailable))

    public let windowID: CGWindowID
    public let layer = CALayer()
    public private(set) var frame: CGRect
    private let connectionID: Int32
    private let context: CAContext

    public convenience init(
        frame: CGRect, connectionID: Int32? = nil, backingScale: CGFloat? = nil, ignoreForScreenCapture: Bool = true, tags: WindowTags = [.floating, .ignoreEvents], colorSpace: CGColorSpace? = nil,
        backing: NSWindow.BackingStoreType = .buffered, contextOptions: [AnyHashable: Any]? = nil
    ) throws(WindowServerError) {
        let backingScale = backingScale ?? frame.displayScale ?? CGFloat(Display.ID.main.scale)
        try WindowServerError.require(backingScale.isFinite && backingScale > 0, .invalidValue(.number(backingScale)))
        let connection = try ServerTransport.connectionID(connectionID)
        try WindowServerError.require(Self.capabilities.contains(.layerContext), .init(CGError.notImplemented))
        let region = try WindowTransaction.region(frame)
        let context = try WindowServerError.require(SLSConnectionID(connection).makeLayerContext(options: contextOptions), or: .init(CGError.cannotComplete))
        var window = kCGNullWindowID
        let status = unsafe SLSConnectionID(connection).newWindow(backing: Int32(backing.rawValue), x: 0, y: 0, region: region, &window)
        switch window {
        case kCGNullWindowID:
            context.invalidateLayer()
            throw WindowServerError(status == .success ? .failure : status)
        default: self.init(windowID: window, frame: frame, connectionID: connection, context: context)
        }
        try WindowServerError.check(status)
        try WindowServerError.check(SLSConnectionID(connection).setWindowTags(window, tags))
        (layer.frame, layer.contentsScale) = (CGRect(origin: .zero, size: frame.size), backingScale)
        try WindowServerError.require(context.configure(layer: layer, colorSpace: colorSpace), .init(CGError.cannotComplete))
        try WindowServerError.check(SLSConnectionID(connection).setWindowLayerContext(window, context))
        try WindowServerError.check(ignoreForScreenCapture ? ServerTransport.ignoreCapture(true, of: window, on: connection) : .success)
    }

    isolated deinit {
        context.invalidateLayer()
        SLSConnectionID(connectionID).releaseWindow(windowID)
    }

    public func updateFrame(_ nextFrame: CGRect, backingScale: CGFloat? = nil, alongside operations: [WindowTransactionOperation] = [], synchronous: Bool = false) throws(WindowServerError) {
        let currentScale = layer.contentsScale
        let scale = backingScale ?? currentScale
        try WindowServerError.require(scale.isFinite && scale > 0, .invalidValue(.number(scale)))
        let isReshaped = frame.size != nextFrame.size || scale != currentScale || !Self.capabilities.contains(.windowMove)
        let placements: [WindowTransactionOperation] =
            switch (frame.origin, isReshaped) {
            case (_, true) where (frame, currentScale) != (nextFrame, scale): [.shape(windowID, nextFrame)]
            case (nextFrame.origin, _): []
            case _: [.move(windowID, to: nextFrame.origin)]
            }
        try commit(operations + placements, synchronous: synchronous)
        CATransaction.withoutActions { (layer.frame, layer.contentsScale, frame) = (CGRect(origin: .zero, size: nextFrame.size), scale, nextFrame) }
    }

    public func setIgnoreForScreenCapture(_ ignored: Bool) throws(WindowServerError) { try WindowServerError.check(ServerTransport.ignoreCapture(ignored, of: windowID, on: connectionID)) }

    public func commit(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(WindowServerError) {
        try WindowTransaction.commit(operations, on: connectionID, synchronous: synchronous)
    }
}
