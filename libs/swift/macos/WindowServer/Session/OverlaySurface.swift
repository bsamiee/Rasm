public import Errors
public import AppKit
public import CoreGraphics
internal import PrivateSPI
public import QuartzCore
public import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct OverlaySurfaceCapabilities: Equatable, Sendable {
    public let hasLayerRim: Bool
    public let hasCAContext: Bool
    public let hasGlassVariant: Bool
    public let hasCASDFLayer: Bool

    public static var live: Self {
        let cornerRadii = unsafe class_getInstanceMethod(CALayer.self, #selector(getter: CALayer.cornerRadii)).flatMap { unsafe method_getTypeEncoding($0) }.map { unsafe String(cString: $0) }
        let attaches = if #_hasSymbol(SLSSetWindowLayerContext) { true } else { false }
        return Self(
            hasLayerRim: cornerRadii?.hasPrefix("{CACornerRadii={CGSize=dd}{CGSize=dd}{CGSize=dd}{CGSize=dd}}") == true
                && [#selector(setter: CALayer.cornerRadii), #selector(setter: CALayer.rimColor), #selector(setter: CALayer.rimWidth), #selector(setter: CALayer.rimOpacity)].allSatisfy(
                    CALayer.instancesRespond(to:)),
            hasCAContext: attaches && NSClassFromString("CAContext") != nil && CAContext.responds(to: #selector(CAContext.init(cgsConnection:options:)))
                && [#selector(setter: CAContext.layer), #selector(setter: CAContext.colorSpace), #selector(CAContext.invalidate)].allSatisfy(CAContext.instancesRespond(to:)),
            hasGlassVariant: [#selector(getter: NSGlassEffectView._variant), #selector(setter: NSGlassEffectView._variant)].allSatisfy(NSGlassEffectView.instancesRespond(to:)),
            hasCASDFLayer: NSClassFromString("CASDFLayer") != nil)
    }

    public init(hasLayerRim: Bool, hasCAContext: Bool, hasGlassVariant: Bool = false, hasCASDFLayer: Bool = false) {
        self.hasLayerRim = hasLayerRim
        self.hasCAContext = hasCAContext
        self.hasGlassVariant = hasGlassVariant
        self.hasCASDFLayer = hasCASDFLayer
    }
}

public struct OverlayRimConfiguration: Equatable, Sendable {
    public let cornerRadii: BezelRadii
    public let color: CGColor?
    public let width: Double
    public let opacity: Float
    public let softRim: Bool

    public init(cornerRadii: BezelRadii, color: CGColor?, width: Double, opacity: Float = 1, softRim: Bool = false) {
        self.cornerRadii = cornerRadii
        self.color = color
        self.width = width
        self.opacity = opacity
        self.softRim = softRim
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private struct ServerWindow: ~Copyable {
    let connectionID: Int32
    let id: CGWindowID

    init(connectionID: Int32, frame: CGRect) throws(DomainError<WindowServerReason>) {
        if #_hasSymbol(unsafe SLSNewWindow), #_hasSymbol(SLSReleaseWindow) {
            let region = try SkyLightRegistry.region(frame)
            var created = kCGNullWindowID
            let status = unsafe SLSNewWindow(connectionID, Int32(NSWindow.BackingStoreType.buffered.rawValue), 0, 0, region, &created)
            self.id =
                switch (status, created) {
                case (.success, kCGNullWindowID): throw DomainError<WindowServerReason>(CGError.failure, subject: "SLSNewWindow")
                case (.success, _): created
                default: throw DomainError<WindowServerReason>(status, subject: "SLSNewWindow")
                }
            self.connectionID = connectionID
        } else {
            throw DomainError<WindowServerReason>(subject: "SLSNewWindow", reason: .absent)
        }
    }

    deinit { SLSReleaseWindow(connectionID, id) }
}

@MainActor public final class OverlaySurface {
    // --- [CONSTANTS]

    public nonisolated static let capabilities = OverlaySurfaceCapabilities.live

    // --- [PROPERTIES]

    private let window: ServerWindow
    private let context: CAContext
    public let layer: CALayer
    public private(set) var frame: CGRect

    private var connectionID: Int32 { window.connectionID }

    public var windowID: CGWindowID { window.id }

    // --- [INITIALIZATION]

    public convenience init(
        frame: CGRect, connection: ServerConnection, backingScale: CGFloat = 2, ignoreForScreenCapture: Bool = true,
        colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
    ) throws(DomainError<WindowServerReason>) {
        try self.init(frame: frame, connectionID: connection.sharedConnectionID, backingScale: backingScale, ignoreForScreenCapture: ignoreForScreenCapture, colorSpace: colorSpace)
    }

    public init(
        frame: CGRect, connectionID: Int32? = nil, backingScale: CGFloat = 2, ignoreForScreenCapture: Bool = true, colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
    ) throws(DomainError<WindowServerReason>) {
        let resolvedConnectionID = try SkyLightRegistry.connectionID(connectionID)
        let createdWindow = try ServerWindow(connectionID: resolvedConnectionID, frame: frame)
        let createdID = createdWindow.id
        let hostLayer = CALayer()
        hostLayer.frame = CGRect(origin: .zero, size: frame.size)
        hostLayer.contentsScale = backingScale
        let attachment = (Self.capabilities.hasCAContext ? CAContext(cgsConnection: UInt32(bitPattern: resolvedConnectionID), options: nil) : nil).map { context in
            context.colorSpace = colorSpace
            context.layer = hostLayer
            return (context, SLSSetWindowLayerContext(resolvedConnectionID, createdID, context))
        }
        switch attachment {
        case let (context, .success)?: self.context = context
        case let (context, status)?:
            context.invalidate()
            throw DomainError<WindowServerReason>(status, subject: "SLSSetWindowLayerContext")
        case nil: throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "CAContextCreate")
        }
        _ = ServerConnection.ignoreCapture(ignoreForScreenCapture, of: createdID, on: resolvedConnectionID)
        self.window = consume createdWindow
        self.layer = hostLayer
        self.frame = frame
    }

    isolated deinit { invalidate() }

    // --- [UPDATES]

    public func updateFrame(_ nextFrame: CGRect, backingScale: CGFloat? = nil, synchronous: Bool = false) throws(DomainError<WindowServerReason>) {
        if frame == nextFrame, backingScale == nil || layer.contentsScale == backingScale { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let applied = Result { () throws(DomainError<WindowServerReason>) in
            try SkyLightRegistry.applySkyLightTransaction([.shape(windowID, nextFrame)], connectionID: connectionID, synchronous: synchronous)
            layer.frame = CGRect(origin: .zero, size: nextFrame.size)
            if let backingScale { layer.contentsScale = backingScale }
        }
        CATransaction.commit()
        try applied.get()
        frame = nextFrame
    }

    public func setIgnoreForScreenCapture(_ ignored: Bool) throws(DomainError<WindowServerReason>) {
        try DomainError<WindowServerReason>.check(ServerConnection.ignoreCapture(ignored, of: windowID, on: connectionID), subject: "SLSSetWindowCaptureIgnore(\(windowID))")
    }

    public func order(_ placement: WindowOrderPlacement, relativeTo otherWindowID: CGWindowID = kCGNullWindowID, synchronous: Bool = false) throws(DomainError<WindowServerReason>) {
        try SkyLightRegistry.applySkyLightTransaction([.order(windowID, relativeTo: otherWindowID, placement: placement)], connectionID: connectionID, synchronous: synchronous)
    }

    public func setLevel(_ level: Int32, synchronous: Bool = false) throws(DomainError<WindowServerReason>) {
        try SkyLightRegistry.applySkyLightTransaction([.level(windowID, level)], connectionID: connectionID, synchronous: synchronous)
    }

    @discardableResult public func configureRim(_ configuration: OverlayRimConfiguration) -> Bool { Self.configureRim(configuration, on: layer) }

    public func invalidate() {
        context.layer = nil
        context.invalidate()
    }

    // --- [STATIC_OPERATIONS]

    @discardableResult public static func configureRim(_ configuration: OverlayRimConfiguration, on layer: CALayer) -> Bool {
        let rimmed = capabilities.hasLayerRim ? layer : nil
        let corner = { (radius: Double) in CGSize(width: radius, height: radius) }
        rimmed?.cornerRadii = CACornerRadii(
            top_left: corner(configuration.cornerRadii.topLeading), top_right: corner(configuration.cornerRadii.topTrailing), bottom_right: corner(configuration.cornerRadii.bottomTrailing),
            bottom_left: corner(configuration.cornerRadii.bottomLeading))
        rimmed?.rimColor = configuration.color
        rimmed?.rimWidth = configuration.width
        rimmed?.rimOpacity = configuration.opacity
        (rimmed?.responds(to: #selector(setter: CALayer.softRim)) == true ? rimmed : nil)?.softRim = configuration.softRim
        return rimmed != nil
    }

    @discardableResult public static func applyGlassVariant(_ variant: Int, to view: NSGlassEffectView) -> Bool {
        let clamped = min(max(variant, 0), 21)
        let varied = capabilities.hasGlassVariant ? view : nil
        varied?._variant = clamped
        return varied?._variant == clamped
    }
}
