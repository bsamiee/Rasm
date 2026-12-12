public import AppKit
public import CoreGraphics
public import Errors
internal import PrivateSPI
public import QuartzCore

// --- [TYPES] ---------------------------------------------------------------------------

public enum OverlayCapability: CaseIterable, Sendable {
    case layerRim
    case layerContext
    case glassVariant
    case sdfLayer

    fileprivate var isPresent: Bool {
        switch self {
        case .layerRim:
            unsafe class_getInstanceMethod(CALayer.self, #selector(getter: CALayer.cornerRadii)).flatMap { method in unsafe method_getTypeEncoding(method) }.map { encoding in
                unsafe String(cString: encoding)
            }?.hasPrefix("{CACornerRadii={CGSize=dd}{CGSize=dd}{CGSize=dd}{CGSize=dd}}") == true
                && [#selector(setter: CALayer.cornerRadii), #selector(setter: CALayer.rimColor), #selector(setter: CALayer.rimWidth), #selector(setter: CALayer.rimOpacity)].allSatisfy(
                    CALayer.instancesRespond(to:))
        case .layerContext:
            SLSSetWindowLayerContext != nil && NSClassFromString("CAContext") != nil && CAContext.responds(to: #selector(CAContext.init(cgsConnection:options:)))
                && [#selector(setter: CAContext.layer), #selector(setter: CAContext.colorSpace), #selector(CAContext.invalidate)].allSatisfy(CAContext.instancesRespond(to:))
        case .glassVariant: [#selector(getter: NSGlassEffectView._variant), #selector(setter: NSGlassEffectView._variant)].allSatisfy(NSGlassEffectView.instancesRespond(to:))
        case .sdfLayer: NSClassFromString("CASDFLayer") != nil
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor public final class OverlaySurface {
    // --- [CONSTANTS]

    public nonisolated static let capabilities = Set(OverlayCapability.allCases.filter(\.isPresent))

    // --- [PROPERTIES]

    public let windowID: CGWindowID
    public let layer = CALayer()
    public private(set) var frame: CGRect
    private let connectionID: Int32
    private let context: CAContext

    // --- [INITIALIZATION]

    public init(
        frame: CGRect, connectionID: Int32? = nil, backingScale: CGFloat = 2, ignoreForScreenCapture: Bool = true, colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
    ) throws(DomainError<WindowServerReason>) {
        let connection = try SkyLightRegistry.connectionID(connectionID)
        context =
            switch Self.capabilities.contains(.layerContext) ? CAContext(cgsConnection: UInt32(bitPattern: connection), options: nil) : nil {
            case let context?: context
            case nil: throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "CAContextCreate")
            }
        let region = try SkyLightRegistry.region(frame)
        var created = kCGNullWindowID
        windowID =
            switch (unsafe SLSNewWindow?(connection, Int32(NSWindow.BackingStoreType.buffered.rawValue), 0, 0, region, &created) ?? .notImplemented, created) {
            case (.success, kCGNullWindowID): throw DomainError<WindowServerReason>(CGError.failure, subject: "SLSNewWindow")
            case (.success, let created): created
            case (let status, _): throw DomainError<WindowServerReason>(status, subject: "SLSNewWindow")
            }
        (self.connectionID, self.frame) = (connection, frame)
        (layer.frame, layer.contentsScale, context.colorSpace, context.layer) = (CGRect(origin: .zero, size: frame.size), backingScale, colorSpace, layer)
        try DomainError<WindowServerReason>.check(SLSSetWindowLayerContext?(connection, windowID, context) ?? .notImplemented, subject: "SLSSetWindowLayerContext")
        _ = SkyLightRegistry.ignoreCapture(ignoreForScreenCapture, of: windowID, on: connection)
    }

    isolated deinit {
        context.layer = nil
        context.invalidate()
        _ = SLSReleaseWindow?(connectionID, windowID)
    }

    // --- [OPERATIONS]

    public func updateFrame(_ nextFrame: CGRect, backingScale: CGFloat? = nil, synchronous: Bool = false) throws(DomainError<WindowServerReason>) {
        let scale = backingScale ?? layer.contentsScale
        _ = try ((frame, layer.contentsScale) == (nextFrame, scale) ? nil : nextFrame).map { nextFrame throws(DomainError<WindowServerReason>) in
            try commit([.shape(windowID, nextFrame)], synchronous: synchronous)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            (layer.frame, layer.contentsScale, frame) = (CGRect(origin: .zero, size: nextFrame.size), scale, nextFrame)
            CATransaction.commit()
        }
    }

    public func setIgnoreForScreenCapture(_ ignored: Bool) throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(SkyLightRegistry.ignoreCapture(ignored, of: windowID, on: connectionID), subject: "SLSSetWindowCaptureIgnore(\(windowID))")
    }

    public func commit(_ operations: [WindowTransactionOperation], synchronous: Bool = false) throws(DomainError<WindowServerReason>) {
        try SkyLightRegistry.commit(operations, on: connectionID, synchronous: synchronous)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CALayer {
    @discardableResult public func applyRim(cornerRadii radii: BezelRadii, color: CGColor?, width: Double, opacity: Float = 1, softRim: Bool = false) -> Bool {
        let corner = { (radius: Double) in CGSize(width: radius, height: radius) }
        let rimmed: Void? = (OverlaySurface.capabilities.contains(.layerRim) ? self : nil).map { layer in
            layer.cornerRadii = CACornerRadii(
                top_left: corner(radii.topLeading), top_right: corner(radii.topTrailing), bottom_right: corner(radii.bottomTrailing), bottom_left: corner(radii.bottomLeading))
            (layer.rimColor, layer.rimWidth, layer.rimOpacity) = (color, width, opacity)
            (layer.responds(to: #selector(setter: Self.softRim)) ? layer : nil)?.softRim = softRim
        }
        return rimmed != nil
    }
}

extension NSGlassEffectView {
    @discardableResult public func applyVariant(_ variant: Int) -> Bool {
        let (varied, clamped) = (OverlaySurface.capabilities.contains(.glassVariant) ? self : nil, variant.clamped(to: 0...21))
        varied?._variant = clamped
        return varied?._variant == clamped
    }
}
