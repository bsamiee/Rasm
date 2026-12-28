public import AppKit
public import CoreGraphics
public import Desktop
internal import MacOSSPI
public import QuartzCore

// --- [TYPES] ---------------------------------------------------------------------------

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
        case .windowMove: SLSTransactionMoveWindowWithGroup != nil
        case .layerRim:
            hasLayerCornerRadii()
                && [#selector(setter: CALayer.cornerRadii), #selector(setter: CALayer.rimColor), #selector(setter: CALayer.rimWidth), #selector(setter: CALayer.rimOpacity)].allSatisfy(
                    CALayer.instancesRespond(to:))
        case .layerContext:
            unsafe SLSSetWindowLayerContext != nil && SLSSetWindowTags != nil && isLayerContextAvailable() && CAContext.responds(to: #selector(CAContext.init(cgsConnection:options:)))
                && [#selector(setter: CAContext.layer), #selector(setter: CAContext.colorSpace), #selector(CAContext.invalidate)].allSatisfy(CAContext.instancesRespond(to:))
        case .glassVariant: [#selector(getter: NSGlassEffectView._variant), #selector(setter: NSGlassEffectView._variant)].allSatisfy(NSGlassEffectView.instancesRespond(to:))
        case .sdfLayer: isSDFLayerAvailable()
        case .backdrop: isBackdropLayerAvailable() && [#selector(setter: CABackdropLayer.scale), #selector(setter: CABackdropLayer.windowServerAware)].allSatisfy(CABackdropLayer.instancesRespond(to:))
        case .backdropLuminance:
            Self.backdrop.isPresent
                && [
                    #selector(setter: CABackdropLayer.enabled), #selector(setter: CABackdropLayer.groupName), #selector(setter: CABackdropLayer.allowsFilteredLuma),
                    #selector(setter: CABackdropLayer.tracksLuma), #selector(setter: CABackdropLayer.lumaUpdateRate), #selector(setter: CABackdropLayer.lumaSubrect)
                ].allSatisfy(CABackdropLayer.instancesRespond(to:))
        }
    }
}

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
        let connection = try ServerTransport.connectionID(connectionID)
        let (create, release) =
            switch (unsafe SLSNewWindow, SLSReleaseWindow) {
            case (let create?, let release?): unsafe (create, release)
            default: throw WindowServerError(CGError.notImplemented)
            }
        let context: CAContext =
            switch Self.capabilities.contains(.layerContext) ? CAContext(cgsConnection: UInt32(bitPattern: connection), options: nil) : nil {
            case let context?: context
            case nil: throw WindowServerError(CGError.cannotComplete)
            }
        var window = kCGNullWindowID
        var pendingContext: CAContext? = context
        defer {
            switch pendingContext {
            case let pending?:
                switch window {
                case kCGNullWindowID: ()
                default: release(connection, window)
                }
                pending.invalidate()
            case nil: ()
            }
        }
        let region = try WindowTransaction.region(frame)
        let status = unsafe create(connection, Int32(NSWindow.BackingStoreType.buffered.rawValue), 0, 0, region, &window)
        try WindowServerError.check(status == .success && window == kCGNullWindowID ? .failure : status)
        try WindowServerError.check(withUnsafePointer(to: tags.rawValue) { bits in unsafe SLSSetWindowTags?(connection, window, bits, Int32(UInt64.bitWidth)) } ?? .notImplemented)
        let layer = CALayer()
        (layer.frame, layer.contentsScale, context.colorSpace, context.layer) = (CGRect(origin: .zero, size: frame.size), backingScale, colorSpace, layer)
        try WindowServerError.check(SLSSetWindowLayerContext?(connection, window, context) ?? .notImplemented)
        switch ignoreForScreenCapture {
        case true: try WindowServerError.check(ServerTransport.ignoreCapture(true, of: window, on: connection))
        case false: ()
        }
        (self.windowID, self.connectionID, self.frame, self.layer, self.context) = (window, connection, frame, layer, context)
        releaseWindow = release
        pendingContext = nil
    }

    isolated deinit {
        context.layer = nil
        context.invalidate()
        releaseWindow(connectionID, windowID)
    }

    public func updateFrame(_ nextFrame: CGRect, backingScale: CGFloat? = nil, alongside operations: [WindowTransactionOperation] = [], synchronous: Bool = false) throws(WindowServerError) {
        let scale = backingScale ?? layer.contentsScale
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
        switch operations {
        case []: ()
        default: try WindowTransaction.commit(operations, on: connectionID, synchronous: synchronous)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    @discardableResult public func applyRim(cornerRadii radii: BezelRadii, color: CGColor?, width: Double, opacity: Float = 1, softRim: Bool = false) -> Bool {
        let corner = { (radius: Double) in CGSize(width: radius, height: radius) }
        switch OverlaySurface.capabilities.contains(.layerRim) ? self : nil {
        case let layer?:
            layer.cornerRadii = CACornerRadii(
                top_left: corner(radii.topLeading), top_right: corner(radii.topTrailing), bottom_right: corner(radii.bottomTrailing), bottom_left: corner(radii.bottomLeading))
            (layer.rimColor, layer.rimWidth, layer.rimOpacity) = (color, width, opacity)
            (layer.responds(to: #selector(setter: Self.softRim)) ? layer : nil)?.softRim = softRim
            return true
        case nil: return false
        }
    }

    public func keepBackdropsWithinWindow() { backdrops.forEach { backdrop in backdrop.windowServerAware = false } }

    var backdrops: [CABackdropLayer] {
        let nested = (sublayers ?? []).flatMap(\.backdrops)
        return OverlaySurface.capabilities.contains(.backdrop) ? [self as? CABackdropLayer].compactMap(\.self) + nested : []
    }
}

extension CATransaction {
    static func withoutActions<Value>(_ change: () -> Value) -> Value {
        begin()
        setDisableActions(true)
        defer { commit() }
        return change()
    }
}

extension NSGlassEffectView {
    private static let variantRange = 0...21

    public var overlayVariant: Int? { OverlaySurface.capabilities.contains(.glassVariant) ? _variant : nil }

    @discardableResult public func applyVariant(_ variant: Int) -> Bool {
        let varied = OverlaySurface.capabilities.contains(.glassVariant) && Self.variantRange.contains(variant) ? self : nil
        varied?._variant = variant
        return varied?._variant == variant
    }
}
