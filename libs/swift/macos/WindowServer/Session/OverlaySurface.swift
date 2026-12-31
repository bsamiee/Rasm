internal import AccessibilityControl
public import AppKit
public import CoreGraphics
public import Desktop
internal import Encoding
internal import MacOSSPI
public import QuartzCore

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class OverlaySurface {
    public nonisolated static let capabilities = Set(OverlayCapability.allCases.filter(\.isPresent))

    public let windowID: CGWindowID
    public let layer: CALayer
    public private(set) var frame: CGRect
    private let connectionID: Int32
    private let context: CAContext
    private let releaseWindow: (Int32, CGWindowID) -> Void

    public init(
        frame: CGRect, connectionID: Int32? = nil, backingScale: CGFloat = 2, ignoreForScreenCapture: Bool = true, tags: WindowTags = [.floating, .ignoreEvents],
        colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
    ) throws(WindowServerError) {
        try WindowServerError.require(backingScale.isFinite && backingScale > 0, .invalidValue(.number(backingScale)))
        let connection = try ServerTransport.connectionID(connectionID)
        let (create, release) =
            switch (unsafe SLSNewWindow, SLSReleaseWindow) {
            case (let create?, let release?) where Self.capabilities.contains(.layerContext): unsafe (create, release)
            default: throw WindowServerError(CGError.notImplemented)
            }
        let context = try WindowServerError.require(CAContext(cgsConnection: UInt32(bitPattern: connection), options: nil), or: .init(CGError.cannotComplete))
        var window = kCGNullWindowID
        var pendingContext: CAContext? = context
        defer { pendingContext.map { pending in Self.release(pending, window: window, on: connection, using: release) } }
        let region = try WindowTransaction.region(frame)
        let status = unsafe create(connection, Int32(NSWindow.BackingStoreType.buffered.rawValue), 0, 0, region, &window)
        try WindowServerError.check(status == .success && window == kCGNullWindowID ? .failure : status)
        try WindowServerError.check(withUnsafePointer(to: tags.rawValue) { bits in unsafe SLSSetWindowTags?(connection, window, bits, Int32(UInt64.bitWidth)) } ?? .notImplemented)
        let layer = CALayer()
        (layer.frame, layer.contentsScale, context.colorSpace, context.layer) = (CGRect(origin: .zero, size: frame.size), backingScale, colorSpace, layer)
        try WindowServerError.check(SLSSetWindowLayerContext?(connection, window, context) ?? .notImplemented)
        try WindowServerError.check(ignoreForScreenCapture ? ServerTransport.ignoreCapture(true, of: window, on: connection) : .success)
        (self.windowID, self.connectionID, self.frame, self.layer, self.context) = (window, connection, frame, layer, context)
        releaseWindow = release
        pendingContext = nil
    }

    isolated deinit { Self.release(context, window: windowID, on: connectionID, using: releaseWindow) }

    public func updateFrame(_ nextFrame: CGRect, backingScale: CGFloat? = nil, alongside operations: [WindowTransactionOperation] = [], synchronous: Bool = false) throws(WindowServerError) {
        let scale = backingScale ?? layer.contentsScale
        try WindowServerError.require(scale.isFinite && scale > 0, .invalidValue(.number(scale)))
        switch (frame.size, layer.contentsScale) {
        case (nextFrame.size, scale) where frame.origin == nextFrame.origin: try commit(operations, synchronous: synchronous)
        case (nextFrame.size, scale) where Self.capabilities.contains(.windowMove):
            try commit(operations + [.move(windowID, to: nextFrame.origin)], synchronous: synchronous)
            frame = nextFrame
        default:
            try commit(operations + [.shape(windowID, nextFrame)], synchronous: synchronous)
            CATransaction.withoutActions { (layer.frame, layer.contentsScale, frame) = (CGRect(origin: .zero, size: nextFrame.size), scale, nextFrame) }
        }
    }

    public func setIgnoreForScreenCapture(_ ignored: Bool) throws(WindowServerError) { try WindowServerError.check(ServerTransport.ignoreCapture(ignored, of: windowID, on: connectionID)) }

    public func commit(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(WindowServerError) {
        try operations.isEmpty ? nil : WindowTransaction.commit(operations, on: connectionID, synchronous: synchronous)
    }

    private static func release(_ context: CAContext, window: CGWindowID, on connection: Int32, using releaseWindow: (Int32, CGWindowID) -> Void) {
        context.layer = nil
        context.invalidate()
        window == kCGNullWindowID ? nil : releaseWindow(connection, window)
    }
}

public enum OverlayCapability: CaseIterable, Sendable {
    case windowMove
    case layerRim
    case layerContext
    case glassVariant
    case sdfLayer
    case backdrop
    case backdropLuminance

    fileprivate var isPresent: Bool {
        switch self {
        case .windowMove: unsafe SLSTransactionCreate != nil && SLSTransactionMoveWindowWithGroup != nil && SLSTransactionCommit != nil
        case .layerRim:
            hasLayerCornerRadii()
                && [#selector(setter: CALayer.cornerRadii), #selector(setter: CALayer.rimColor), #selector(setter: CALayer.rimWidth), #selector(setter: CALayer.rimOpacity)].allSatisfy(
                    CALayer.instancesRespond(to:))
        case .layerContext:
            unsafe SLSNewWindow != nil && SLSReleaseWindow != nil && CGSNewRegionWithRect != nil && SLSSetWindowLayerContext != nil && SLSSetWindowTags != nil && isLayerContextAvailable()
                && CAContext.responds(to: #selector(CAContext.init(cgsConnection:options:)))
                && [#selector(setter: CAContext.layer), #selector(setter: CAContext.colorSpace), #selector(CAContext.invalidate)].allSatisfy(CAContext.instancesRespond(to:))
        case .glassVariant: hasGlassVariant()
        case .sdfLayer: isSDFLayerAvailable()
        case .backdrop: isBackdropLayerAvailable() && [#selector(getter: CABackdropLayer.scale), #selector(setter: CABackdropLayer.scale)].allSatisfy(CABackdropLayer.instancesRespond(to:))
        case .backdropLuminance:
            isBackdropLayerAvailable()
                && [
                    #selector(setter: CABackdropLayer.scale), #selector(setter: CABackdropLayer.windowServerAware), #selector(setter: CABackdropLayer.enabled),
                    #selector(setter: CABackdropLayer.groupName), #selector(setter: CABackdropLayer.allowsFilteredLuma), #selector(setter: CABackdropLayer.tracksLuma),
                    #selector(setter: CABackdropLayer.lumaUpdateRate), #selector(setter: CABackdropLayer.lumaSubrect)
                ].allSatisfy(CABackdropLayer.instancesRespond(to:))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    @discardableResult public func applyRim(cornerRadii radii: BezelRadii, color: CGColor?, width: Double, opacity: Float = 1, softRim: Bool = false) -> Bool {
        let corner = { (radius: Double) in CGSize(width: radius, height: radius) }
        let layer = OverlaySurface.capabilities.contains(.layerRim) ? self : nil
        layer?.cornerRadii = CACornerRadii(
            top_left: corner(radii.topLeading), top_right: corner(radii.topTrailing), bottom_right: corner(radii.bottomTrailing), bottom_left: corner(radii.bottomLeading))
        layer?.rimColor = color
        layer?.rimWidth = width
        layer?.rimOpacity = opacity
        (layer?.responds(to: #selector(setter: Self.softRim)) == true ? layer : nil)?.softRim = softRim
        return layer != nil
    }

    public func keepBackdropsWithinWindow() {
        let available = isBackdropLayerAvailable() ? self : nil
        let backdrop = available as? CABackdropLayer
        (backdrop?.responds(to: #selector(setter: CABackdropLayer.windowServerAware)) == true ? backdrop : nil)?.windowServerAware = false
        available?.sublayers?.forEach { $0.keepBackdropsWithinWindow() }
    }
}

extension CATransaction {
    public static func withoutActions<Value>(_ change: () -> Value) -> Value {
        begin()
        setDisableActions(true)
        defer { commit() }
        return change()
    }
}

extension NSGlassEffectView {
    package nonisolated static let variantRange = 0...21

    public var overlayVariant: Int? { OverlaySurface.capabilities.contains(.glassVariant) ? _variant : nil }

    @discardableResult public func applyVariant(_ variant: Int) -> Bool {
        let varied = OverlaySurface.capabilities.contains(.glassVariant) && Self.variantRange.contains(variant) ? self : nil
        varied?._variant = variant
        return varied?._variant == variant
    }
}
