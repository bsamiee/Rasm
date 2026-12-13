package import AppKit
package import CoreGraphics
package import Desktop
internal import MacOSSPI
package import QuartzCore

// --- [TYPES] ---------------------------------------------------------------------------

package enum OverlayCapability: CaseIterable, Sendable {
    case layerRim
    case layerContext
    case glassVariant
    case sdfLayer

    fileprivate var isPresent: Bool {
        switch self {
        case .layerRim:
            unsafe class_getInstanceMethod(CALayer.self, #selector(getter: CALayer.cornerRadii))
                .flatMap { method in unsafe method_getTypeEncoding(method) }
                .map { encoding in unsafe String(cString: encoding) }?
                .hasPrefix("{CACornerRadii={CGSize=dd}{CGSize=dd}{CGSize=dd}{CGSize=dd}}") == true
                && [#selector(setter: CALayer.cornerRadii), #selector(setter: CALayer.rimColor), #selector(setter: CALayer.rimWidth), #selector(setter: CALayer.rimOpacity)]
                    .allSatisfy(CALayer.instancesRespond(to:))
        case .layerContext:
            SLSSetWindowLayerContext != nil
                && NSClassFromString("CAContext") != nil
                && CAContext.responds(to: #selector(CAContext.init(cgsConnection:options:)))
                && [#selector(setter: CAContext.layer), #selector(setter: CAContext.colorSpace), #selector(setter: CAContext.invalidate)]
                    .allSatisfy(CAContext.instancesRespond(to:))
        case .glassVariant:
            [#selector(getter: NSGlassEffectView._variant), #selector(setter: NSGlassEffectView._variant)]
                .allSatisfy(NSGlassEffectView.instancesRespond(to:))
        case .sdfLayer: NSClassFromString("CASDFLayer") != nil
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor package final class OverlaySurface {
    // --- [CONSTANTS]

    package nonisolated static let capabilities = Set(OverlayCapability.allCases.filter(\.isPresent))

    // --- [PROPERTIES]

    package let windowID: CGWindowID
    package let layer: CALayer
    package private(set) var frame: CGRect
    private let connectionID: Int32
    private let context: CAContext
    private let releaseWindow: (Int32, CGWindowID) -> Void

    // --- [INITIALIZATION]

    package init(
        frame: CGRect,
        connectionID: Int32? = nil,
        backingScale: CGFloat = 2,
        ignoreForScreenCapture: Bool = true,
        colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
    ) throws(WindowServerError) {
        let connection = try SkyLightRegistry.connectionID(connectionID)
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
        let region = try SkyLightRegistry.region(frame)
        let status = unsafe create(connection, Int32(NSWindow.BackingStoreType.buffered.rawValue), 0, 0, region, &window)
        try WindowServerError.check(status == .success && window == kCGNullWindowID ? .failure : status)
        let layer = CALayer()
        (layer.frame, layer.contentsScale, context.colorSpace, context.layer) = (CGRect(origin: .zero, size: frame.size), backingScale, colorSpace, layer)
        try WindowServerError.check(SLSSetWindowLayerContext?(connection, window, context) ?? .notImplemented)
        _ = SkyLightRegistry.ignoreCapture(ignoreForScreenCapture, of: window, on: connection)
        (self.windowID, self.connectionID, self.frame, self.layer, self.context) = (window, connection, frame, layer, context)
        releaseWindow = release
        pendingContext = nil
    }

    isolated deinit {
        context.layer = nil
        context.invalidate()
        releaseWindow(connectionID, windowID)
    }

    // --- [OPERATIONS]

    package func updateFrame(_ nextFrame: CGRect, backingScale: CGFloat? = nil, synchronous: Bool = false) throws(WindowServerError) {
        let scale = backingScale ?? layer.contentsScale
        switch (frame, layer.contentsScale) == (nextFrame, scale) ? nil : nextFrame {
        case let updated?:
            try commit([.shape(windowID, updated)], synchronous: synchronous)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            (layer.frame, layer.contentsScale, frame) = (CGRect(origin: .zero, size: updated.size), scale, updated)
            CATransaction.commit()
        case nil: ()
        }
    }

    package func setIgnoreForScreenCapture(_ ignored: Bool) throws(WindowServerError) {
        try WindowServerError.check(SkyLightRegistry.ignoreCapture(ignored, of: windowID, on: connectionID))
    }

    package func commit(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(WindowServerError) {
        try SkyLightRegistry.commit(operations, on: connectionID, synchronous: synchronous)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    @discardableResult package func applyRim(cornerRadii radii: BezelRadii, color: CGColor?, width: Double, opacity: Float = 1, softRim: Bool = false) -> Bool {
        let corner = { (radius: Double) in CGSize(width: radius, height: radius) }
        switch OverlaySurface.capabilities.contains(.layerRim) ? self : nil {
        case let layer?:
            layer.cornerRadii = CACornerRadii(
                topLeft: corner(radii.topLeading),
                topRight: corner(radii.topTrailing),
                bottomRight: corner(radii.bottomTrailing),
                bottomLeft: corner(radii.bottomLeading)
            )
            (layer.rimColor, layer.rimWidth, layer.rimOpacity) = (color, width, opacity)
            (layer.responds(to: #selector(setter: Self.softRim)) ? layer : nil)?.softRim = softRim
            return true
        case nil: return false
        }
    }
}

extension NSGlassEffectView {
    private static let variantRange = 0...21

    package var overlayVariant: Int? { OverlaySurface.capabilities.contains(.glassVariant) ? _variant : nil }

    @discardableResult package func applyVariant(_ variant: Int) -> Bool {
        let clamped = min(max(variant, Self.variantRange.lowerBound), Self.variantRange.upperBound)
        let varied = OverlaySurface.capabilities.contains(.glassVariant) ? self : nil
        varied?._variant = clamped
        return varied?._variant == clamped
    }
}
