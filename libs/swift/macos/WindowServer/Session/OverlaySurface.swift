public import Errors
public import AppKit
public import CoreGraphics
internal import PrivateSPI.LayerSurface
internal import PrivateSPI.SkyLightConnection
public import QuartzCore
public import WindowLayout

// --- [MODELS] --------------------------------------------------------------------------

public struct OverlaySurfaceCapabilities: Equatable, Sendable {
    public let hasLayerRim: Bool
    public let hasCAContext: Bool
    public let hasGlassVariant: Bool
    public let hasCASDFLayer: Bool

    public static var live: Self {
        Self(
            hasLayerRim: rasm_layer_rim_available_check(),
            hasCAContext: rasm_ca_context_available_check(),
            hasGlassVariant: rasm_glass_variant_available_check(),
            hasCASDFLayer: rasm_ca_sdf_layer_available_check(),
        )
    }

    public init(
        hasLayerRim: Bool,
        hasCAContext: Bool,
        hasGlassVariant: Bool = false,
        hasCASDFLayer: Bool = false,
    ) {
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

    public init(
        cornerRadii: BezelRadii,
        color: CGColor?,
        width: Double,
        opacity: Float = 1,
        softRim: Bool = false,
    ) {
        self.cornerRadii = cornerRadii
        self.color = color
        self.width = width
        self.opacity = opacity
        self.softRim = softRim
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class OverlaySurface {
    // --- [CONSTANTS]

    public nonisolated static var capabilities: OverlaySurfaceCapabilities {
        .live
    }

    // --- [PROPERTIES]

    private let connectionID: Int32
    private let window: SLSWindow
    private let context: CAContextHandle
    public let layer: CALayer
    public private(set) var frame: CGRect

    public var windowID: CGWindowID {
        window.window_id
    }

    // --- [INITIALIZATION]

    public convenience init(
        frame: CGRect,
        connection: ServerConnection,
        backingScale: CGFloat = 2,
        ignoreForScreenCapture: Bool = true,
        colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
    ) throws(DomainError<WindowServerReason>) {
        try self.init(
            frame: frame,
            connectionID: connection.sharedConnectionID,
            backingScale: backingScale,
            ignoreForScreenCapture: ignoreForScreenCapture,
            colorSpace: colorSpace,
        )
    }

    public init(
        frame: CGRect,
        connectionID: Int32? = nil,
        backingScale: CGFloat = 2,
        ignoreForScreenCapture: Bool = true,
        colorSpace: CGColorSpace? = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3),
    ) throws(DomainError<WindowServerReason>) {
        let resolvedConnectionID = connectionID ?? rasm_sls_main_connection_get()
        guard resolvedConnectionID != 0 else {
            throw DomainError<WindowServerReason>(CGError.invalidConnection, subject: "OverlaySurface")
        }
        var createdWindow = SLSWindow()
        let createStatus =
            unsafe CGError(
                rawValue: rasm_sls_window_create(
                    resolvedConnectionID,
                    frame,
                    Int32(NSWindow.BackingStoreType.buffered.rawValue),
                    &createdWindow,
                )
            ) ?? .failure
        guard createStatus == .success, createdWindow.window_id != kCGNullWindowID else {
            throw DomainError<WindowServerReason>(createStatus, subject: "SLSNewWindow")
        }
        guard let createdContext = rasm_ca_context_create(resolvedConnectionID, nil) else {
            throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "CAContextCreate")
        }
        _ = rasm_ca_context_color_space_set(createdContext, colorSpace)
        let hostLayer = CALayer()
        hostLayer.frame = CGRect(origin: .zero, size: frame.size)
        hostLayer.contentsScale = backingScale
        guard rasm_ca_context_layer_set(createdContext, hostLayer) else {
            rasm_ca_context_invalidate(createdContext)
            throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "CAContextSetLayer")
        }
        let attachStatus =
            CGError(rawValue: rasm_sls_window_layer_context_set(resolvedConnectionID, createdWindow.window_id, createdContext)) ?? .failure
        guard attachStatus == .success else {
            rasm_ca_context_invalidate(createdContext)
            throw DomainError<WindowServerReason>(attachStatus, subject: "SLSSetWindowLayerContext")
        }
        if ignoreForScreenCapture {
            _ = rasm_sls_window_capture_ignore_set(resolvedConnectionID, createdWindow.window_id, true)
        }
        self.connectionID = resolvedConnectionID
        self.window = consume createdWindow
        self.context = createdContext
        self.layer = hostLayer
        self.frame = frame
    }

    isolated deinit {
        invalidate()
    }

    // --- [UPDATES]

    public func updateFrame(
        _ nextFrame: CGRect,
        backingScale: CGFloat? = nil,
        synchronous: Bool = false,
    ) throws(DomainError<WindowServerReason>) {
        if frame == nextFrame, backingScale == nil || layer.contentsScale == backingScale {
            return
        }
        guard let transaction = rasm_sls_transaction_create(connectionID) else {
            throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "SLSTransactionCreate")
        }
        let shapeStatus = CGError(rawValue: transaction.setShape(nextFrame, for: window.window_id)) ?? .failure
        guard shapeStatus == .success else {
            throw DomainError<WindowServerReason>(shapeStatus, subject: "SLSTransactionSetWindowShape")
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.frame = CGRect(origin: .zero, size: nextFrame.size)
        if let backingScale {
            layer.contentsScale = backingScale
        }
        let commitStatus = CGError(rawValue: transaction.commit(synchronous: synchronous)) ?? .failure
        CATransaction.commit()
        guard commitStatus == .success else {
            throw DomainError<WindowServerReason>(commitStatus, subject: "SLSTransactionCommit")
        }
        frame = nextFrame
    }

    public func setIgnoreForScreenCapture(_ ignored: Bool) throws(DomainError<WindowServerReason>) {
        let status = CGError(rawValue: rasm_sls_window_capture_ignore_set(connectionID, window.window_id, ignored)) ?? .failure
        guard status == .success else {
            throw DomainError<WindowServerReason>(status, subject: "SLSSetWindowCaptureIgnore(\(window.window_id))")
        }
    }

    public func order(
        _ placement: WindowOrderPlacement,
        relativeTo otherWindowID: CGWindowID = kCGNullWindowID,
        synchronous: Bool = false,
    ) throws(DomainError<WindowServerReason>) {
        try commitTransaction(synchronous: synchronous, subject: "SLSTransactionOrderWindow") { transaction in
            transaction.order(window.window_id, mode: placement.rawValue, relativeTo: otherWindowID)
        }
    }

    public func setLevel(_ level: Int32, synchronous: Bool = false) throws(DomainError<WindowServerReason>) {
        try commitTransaction(synchronous: synchronous, subject: "SLSTransactionSetWindowLevel") { transaction in
            transaction.setLevel(level, for: window.window_id)
        }
    }

    @discardableResult
    public func configureRim(_ configuration: OverlayRimConfiguration) -> Bool {
        Self.configureRim(configuration, on: layer)
    }

    public func invalidate() {
        _ = rasm_ca_context_layer_set(context, nil)
        rasm_ca_context_invalidate(context)
    }

    private func commitTransaction(
        synchronous: Bool,
        subject: String,
        _ apply: (SLSTransaction) -> Int32,
    ) throws(DomainError<WindowServerReason>) {
        guard let transaction = rasm_sls_transaction_create(connectionID) else {
            throw DomainError<WindowServerReason>(CGError.cannotComplete, subject: "SLSTransactionCreate")
        }
        let stepStatus = CGError(rawValue: apply(transaction)) ?? .failure
        guard stepStatus == .success else {
            throw DomainError<WindowServerReason>(stepStatus, subject: subject)
        }
        let commitStatus = CGError(rawValue: transaction.commit(synchronous: synchronous)) ?? .failure
        guard commitStatus == .success else {
            throw DomainError<WindowServerReason>(commitStatus, subject: "SLSTransactionCommit")
        }
    }

    // --- [STATIC_OPERATIONS]

    @discardableResult
    public static func configureRim(_ configuration: OverlayRimConfiguration, on layer: CALayer) -> Bool {
        let radii = CornerRadii(
            top_leading: configuration.cornerRadii.topLeading,
            top_trailing: configuration.cornerRadii.topTrailing,
            bottom_trailing: configuration.cornerRadii.bottomTrailing,
            bottom_leading: configuration.cornerRadii.bottomLeading,
        )
        return rasm_layer_rim_set(
            layer,
            radii,
            configuration.color,
            configuration.width,
            configuration.opacity,
            configuration.softRim,
        )
    }

    @discardableResult
    public static func applyGlassVariant(_ variant: Int, to view: NSGlassEffectView) -> Bool {
        rasm_glass_variant_set(view, Int64(variant))
    }
}
