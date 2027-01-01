internal import AccessibilityControl
internal import Algorithms
public import AppKit
public import CoreGraphics
public import Desktop
internal import Encoding
internal import MacOSSPI
internal import MemberwiseInit
public import QuartzCore

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.private) @MainActor public final class OverlaySurface {
    public nonisolated static let capabilities = Set(OverlayCapability.allCases.filter(\.isPresent))

    public let windowID: CGWindowID
    public let layer = CALayer()
    public private(set) var frame: CGRect
    private let connectionID: Int32
    private let context: CAContext

    public convenience init(
        frame: CGRect, connectionID: Int32? = nil, backingScale: CGFloat? = nil, ignoreForScreenCapture: Bool = true, tags: WindowTags = [.floating, .ignoreEvents],
        colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
    ) throws(WindowServerError) {
        let backingScale = backingScale ?? frame.displayScale ?? CGFloat(Display.ID.main.scale)
        try WindowServerError.require(backingScale.isFinite && backingScale > 0, .invalidValue(.number(backingScale)))
        let connection = try ServerTransport.connectionID(connectionID)
        try WindowServerError.require(Self.capabilities.contains(.layerContext), .init(CGError.notImplemented))
        let region = try WindowTransaction.region(frame)
        let context = try WindowServerError.require(CAContext(cgsConnection: UInt32(bitPattern: connection), options: nil), or: .init(CGError.cannotComplete))
        var window = kCGNullWindowID
        let status = unsafe SLSNewWindow?(connection, Int32(NSWindow.BackingStoreType.buffered.rawValue), 0, 0, region, &window) ?? .notImplemented
        switch window {
        case kCGNullWindowID:
            context.invalidate()
            throw WindowServerError(status == .success ? .failure : status)
        default: self.init(windowID: window, frame: frame, connectionID: connection, context: context)
        }
        try WindowServerError.check(status)
        try WindowServerError.check(withUnsafePointer(to: tags.rawValue) { bits in unsafe SLSSetWindowTags?(connection, window, bits, Int32(WindowTags.RawValue.bitWidth)) } ?? .notImplemented)
        (layer.frame, layer.contentsScale, context.colorSpace, context.layer) = (CGRect(origin: .zero, size: frame.size), backingScale, colorSpace, layer)
        try WindowServerError.check(SLSSetWindowLayerContext?(connection, window, context) ?? .notImplemented)
        try WindowServerError.check(ignoreForScreenCapture ? ServerTransport.ignoreCapture(true, of: window, on: connection) : .success)
    }

    isolated deinit {
        context.layer = nil
        context.invalidate()
        SLSReleaseWindow?(connectionID, windowID)
    }

    public func updateFrame(_ nextFrame: CGRect, backingScale: CGFloat? = nil, alongside operations: [WindowTransactionOperation] = [], synchronous: Bool = false) throws(WindowServerError) {
        let currentScale = layer.contentsScale
        let scale = backingScale ?? currentScale
        try WindowServerError.require(scale.isFinite && scale > 0, .invalidValue(.number(scale)))
        switch (frame.size, currentScale) {
        case (nextFrame.size, scale) where frame.origin == nextFrame.origin: try commit(operations, synchronous: synchronous)
        case (nextFrame.size, scale) where Self.capabilities.contains(.windowMove):
            try WindowTransaction.commit(chain(operations, CollectionOfOne(.move(windowID, to: nextFrame.origin))), on: connectionID, synchronous: synchronous)
            frame = nextFrame
        default:
            try WindowTransaction.commit(chain(operations, CollectionOfOne(.shape(windowID, nextFrame))), on: connectionID, synchronous: synchronous)
            CATransaction.withoutActions { (layer.frame, layer.contentsScale, frame) = (CGRect(origin: .zero, size: nextFrame.size), scale, nextFrame) }
        }
    }

    public func setIgnoreForScreenCapture(_ ignored: Bool) throws(WindowServerError) { try WindowServerError.check(ServerTransport.ignoreCapture(ignored, of: windowID, on: connectionID)) }

    public func commit(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(WindowServerError) {
        try operations.isEmpty ? nil : WindowTransaction.commit(operations, on: connectionID, synchronous: synchronous)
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
            hasLayerCornerRadii() && [#selector(setter: CALayer.rimColor), #selector(setter: CALayer.rimWidth), #selector(setter: CALayer.rimOpacity)].allSatisfy(CALayer.instancesRespond(to:))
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
        switch (OverlaySurface.capabilities.contains(.layerRim), responds(to: #selector(setter: CALayer.softRim))) {
        case (false, _): return false
        case (true, true): self.softRim = softRim
        case (true, false): break
        }
        func corner(_ radius: Double) -> CGSize { CGSize(width: radius, height: radius) }
        cornerRadii = CACornerRadii(top_left: corner(radii.topLeading), top_right: corner(radii.topTrailing), bottom_right: corner(radii.bottomTrailing), bottom_left: corner(radii.bottomLeading))
        (rimColor, rimWidth, rimOpacity) = (color, width, opacity)
        return true
    }
}

extension NSGlassEffectView {
    package nonisolated static let variantRange = 0...21

    public var overlayVariant: Int? { OverlaySurface.capabilities.contains(.glassVariant) ? _variant : nil }

    @discardableResult public func applyVariant(_ variant: Int) -> Bool {
        switch variant {
        case Self.variantRange where OverlaySurface.capabilities.contains(.glassVariant):
            _variant = variant
            return _variant == variant
        default: return false
        }
    }
}
