public import AppKit
public import CoreGraphics
public import Effects
internal import Foundation
internal import MetalPipeline
internal import Motion
internal import PrivateSPI.SkyLightSession
internal import PrivateSPI.WindowOverlay
internal import QuartzCore
public import SwiftUI
public import WindowLayout
public import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum FocusBorderRenderStrategy: Equatable, Sendable {
    case fastLayerRim
    case fastShapeLayer
    case metalShader(style: FocusBorderStyle, glowEnabled: Bool)

    public static func select(
        style: FocusBorderStyle,
        glowRadius: CGFloat,
        preferFastPath: Bool,
        hasRail: Bool,
        capabilities: FocusBorderCapabilities,
    ) -> Self {
        let wantsShader = style != .solid || glowRadius > 0 || hasRail || !preferFastPath
        guard !wantsShader else {
            return .metalShader(style: style, glowEnabled: glowRadius > 0)
        }
        return switch (capabilities.hasCAContext, capabilities.hasLayerRim) {
            case (true, true): .fastLayerRim
            case (true, false): .fastShapeLayer
            case (false, _): .metalShader(style: style, glowEnabled: glowRadius > 0)
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FocusBorderCapabilities: Equatable, Sendable {
    public let hasLayerRim: Bool
    public let hasCAContext: Bool
    public let hasWindowManagementOrdering: Bool

    public static var live: Self {
        Self(
            hasLayerRim: rasm_layer_rim_available_check(),
            hasCAContext: rasm_ca_context_available_check(),
            hasWindowManagementOrdering: rasm_wm_ordering_available_check(),
        )
    }

    public init(
        hasLayerRim: Bool,
        hasCAContext: Bool,
        hasWindowManagementOrdering: Bool,
    ) {
        self.hasLayerRim = hasLayerRim
        self.hasCAContext = hasCAContext
        self.hasWindowManagementOrdering = hasWindowManagementOrdering
    }
}

public struct FocusBorderConfiguration: Equatable, Sendable {
    public static let `default` = Self()

    public let style: FocusBorderStyle
    public let alignment: FocusBorderAlignment
    public let thickness: CGFloat
    public let glowRadius: CGFloat
    public let cornerRadii: BezelRadii
    public let primaryColor: SIMD4<Float>?
    public let secondaryColor: SIMD4<Float>?
    public let glowColor: SIMD4<Float>?
    public let hdrBoost: Float
    public let railWidth: Float
    public let sheenWidth: Float
    public let animationSpeed: Float
    public let tabbedRail: Bool
    public let stackedRail: Bool
    public let railOffset: Float
    public let railSpan: Float
    public let fadeDuration: CFTimeInterval
    public let preferFastPath: Bool
    public let ignoreForScreencapture: Bool

    public init(
        style: FocusBorderStyle = .solid,
        alignment: FocusBorderAlignment = .outside,
        thickness: CGFloat = 2.5,
        glowRadius: CGFloat = 0,
        cornerRadii: BezelRadii = .uniform(12),
        primaryColor: SIMD4<Float>? = nil,
        secondaryColor: SIMD4<Float>? = nil,
        glowColor: SIMD4<Float>? = nil,
        hdrBoost: Float = 0.15,
        railWidth: Float = 3,
        sheenWidth: Float = 0.2,
        animationSpeed: Float = 1,
        tabbedRail: Bool = false,
        stackedRail: Bool = false,
        railOffset: Float = 0,
        railSpan: Float = 0,
        fadeDuration: CFTimeInterval = 0.14,
        preferFastPath: Bool = true,
        ignoreForScreencapture: Bool = true,
    ) {
        self.style = style
        self.alignment = alignment
        self.thickness = max(0.5, thickness)
        self.glowRadius = max(0, glowRadius)
        self.cornerRadii = cornerRadii
        self.primaryColor = primaryColor
        self.secondaryColor = secondaryColor
        self.glowColor = glowColor
        self.hdrBoost = max(0, hdrBoost)
        self.railWidth = max(0, railWidth)
        self.sheenWidth = max(0.02, sheenWidth)
        self.animationSpeed = max(0, animationSpeed)
        self.tabbedRail = tabbedRail
        self.stackedRail = stackedRail
        self.railOffset = railOffset
        self.railSpan = max(0, railSpan)
        self.fadeDuration = max(0, fadeDuration)
        self.preferFastPath = preferFastPath
        self.ignoreForScreencapture = ignoreForScreencapture
    }

    public var hasRail: Bool {
        (tabbedRail || stackedRail) && railSpan > 0
    }
}

public struct FocusBorderTarget: Equatable, Sendable {
    public let frame: CGRect
    public let relativeWindowID: CGWindowID?
    public let cornerRadii: BezelRadii?

    public init(
        frame: CGRect,
        relativeWindowID: CGWindowID? = nil,
        cornerRadii: BezelRadii? = nil,
    ) {
        self.frame = frame
        self.relativeWindowID = relativeWindowID
        self.cornerRadii = cornerRadii
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class FocusBorderOverlayController {
    private static let orderAbove: Int32 = 1
    private static let opacityAnimationKey = "opacity"

    public private(set) var target: FocusBorderTarget?
    public private(set) var activeStrategy: FocusBorderRenderStrategy?
    public private(set) var isVisible = false

    private var configuration: FocusBorderConfiguration
    private let capabilities: FocusBorderCapabilities
    private let connectionID: Int32
    private var skyLightWindowID: UInt32?
    private var skyLightWindowFrame: CGRect?
    private var caContext: CFTypeRef?
    private var hostLayer: CALayer?
    private var shapeLayer: CAShapeLayer?
    private var backingScale: CGFloat = 2
    private var teardownGeneration: UInt64 = 0
    private let shaderPanel: SurfacePanel<FocusBorderShaderView>

    public init(
        configuration: FocusBorderConfiguration = .default,
        capabilities: FocusBorderCapabilities = .live,
        connectionID: Int32? = nil,
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping WindowSpaceBinder = { _ in },
        presenter: SurfacePanelPresenter = .live,
    ) {
        self.configuration = configuration
        self.capabilities = capabilities
        self.connectionID = connectionID ?? (capabilities.hasCAContext ? rasm_sls_main_connection_get() : 0)
        self.shaderPanel = SurfacePanel(
            archetype: .hud,
            profileOverride: .hudOverlay(),
            makePanel: makePanel,
            spaceBinder: spaceBinder,
            presenter: presenter,
        ) {
            FocusBorderShaderView(target: nil, configuration: configuration)
        }
    }

    isolated deinit {
        tearDownFastSurface()
    }

    public func show(
        target nextTarget: FocusBorderTarget,
        configuration overrideConfiguration: FocusBorderConfiguration? = nil,
        referenceScreen: NSScreen? = nil,
    ) {
        let wasVisible = isVisible
        if let overrideConfiguration {
            configuration = overrideConfiguration
        }
        if let referenceScreen {
            backingScale = referenceScreen.backingScaleFactor
        }
        teardownGeneration &+= 1
        hostLayer?.removeAnimation(forKey: Self.opacityAnimationKey)
        hostLayer?.opacity = 1
        target = nextTarget
        let strategy = FocusBorderRenderStrategy.select(
            style: configuration.style,
            glowRadius: configuration.glowRadius,
            preferFastPath: configuration.preferFastPath,
            hasRail: configuration.hasRail,
            capabilities: capabilities,
        )
        switch strategy {
            case .fastLayerRim, .fastShapeLayer:
                shaderPanel.dismiss(reason: .programmatic, animated: false)
                if presentFastSurface(target: nextTarget, useLayerRim: strategy == .fastLayerRim, fadeIn: !wasVisible) {
                    activeStrategy = strategy
                } else {
                    activeStrategy = .metalShader(style: configuration.style, glowEnabled: configuration.glowRadius > 0)
                    presentShaderPanel(target: nextTarget, referenceScreen: referenceScreen)
                }
            case .metalShader:
                activeStrategy = strategy
                tearDownFastSurface()
                presentShaderPanel(target: nextTarget, referenceScreen: referenceScreen)
        }
        isVisible = true
    }

    public func hide(animated: Bool = true) {
        isVisible = false
        target = nil
        activeStrategy = nil
        teardownGeneration &+= 1
        if let hostLayer, animated, configuration.fadeDuration > 0 {
            let generation = teardownGeneration
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, teardownGeneration == generation else { return }
                    tearDownFastSurface()
                }
            }
            animateLayerOpacity(hostLayer, from: 1, to: 0, duration: configuration.fadeDuration)
            CATransaction.commit()
        } else {
            tearDownFastSurface()
        }
        shaderPanel.dismiss(reason: .programmatic, animated: animated)
    }

    private func presentFastSurface(target nextTarget: FocusBorderTarget, useLayerRim: Bool, fadeIn: Bool) -> Bool {
        guard capabilities.hasCAContext, connectionID != 0 else { return false }
        let baseRadii = nextTarget.cornerRadii ?? configuration.cornerRadii
        let radii = FocusBorderGeometry.adjustedRadii(
            baseRadii,
            thickness: configuration.thickness,
            alignment: configuration.alignment,
        )
        let outerBounds = FocusBorderGeometry.outerFrame(
            for: nextTarget.frame,
            thickness: configuration.thickness,
            alignment: configuration.alignment,
            glowRadius: 0,
        )
        guard let wid = ensureSkyLightWindow(frame: outerBounds) else { return false }
        let cgColor = FocusBorderGeometry.makeCGColor(
            configuration.primaryColor,
            fallback: NSColor.controlAccentColor,
        )
        let layer = ensureFastLayer(bounds: CGRect(origin: .zero, size: outerBounds.size))
        configureFastLayer(layer, bounds: outerBounds, radii: radii, color: cgColor, useLayerRim: useLayerRim)
        if let caContext {
            _ = rasm_ca_context_layer_set(caContext, layer)
            _ = rasm_sls_window_layer_context_set(connectionID, wid, caContext)
        }
        if configuration.ignoreForScreencapture {
            _ = rasm_sls_window_capture_ignore_set(connectionID, wid, true)
        }
        if let relativeID = nextTarget.relativeWindowID, relativeID != kCGNullWindowID,
            let transaction = rasm_sls_transaction_create(connectionID)
        {
            _ = rasm_sls_transaction_window_order_set(transaction, wid, Self.orderAbove, relativeID)
            _ = rasm_sls_transaction_commit(transaction, 0)
        }
        if fadeIn, configuration.fadeDuration > 0 {
            animateLayerOpacity(layer, from: 0, to: 1, duration: configuration.fadeDuration)
        }
        return true
    }

    private func presentShaderPanel(target nextTarget: FocusBorderTarget, referenceScreen: NSScreen?) {
        let outerBounds = FocusBorderGeometry.outerFrame(
            for: nextTarget.frame,
            thickness: configuration.thickness,
            alignment: configuration.alignment,
            glowRadius: configuration.glowRadius,
        )
        shaderPanel.updateContent(FocusBorderShaderView(target: nextTarget, configuration: configuration))
        shaderPanel.presentOrUpdate(frame: outerBounds, referenceScreen: referenceScreen)
        if let panelWindow = shaderPanel.panelWindow {
            if configuration.ignoreForScreencapture, panelWindow.windowNumber > 0, connectionID != 0 {
                _ = rasm_sls_window_capture_ignore_set(connectionID, UInt32(panelWindow.windowNumber), true)
            }
            if let relativeID = nextTarget.relativeWindowID, relativeID != kCGNullWindowID {
                let orderedWithWM =
                    capabilities.hasWindowManagementOrdering
                    && rasm_wm_window_order_relative(panelWindow, Self.orderAbove, relativeID)
                if !orderedWithWM {
                    panelWindow.order(.above, relativeTo: Int(relativeID))
                }
            }
        }
    }

    private func ensureSkyLightWindow(frame: CGRect) -> UInt32? {
        if let skyLightWindowID, skyLightWindowFrame == frame {
            return skyLightWindowID
        }
        if skyLightWindowID != nil {
            tearDownFastSurface()
        }
        var createdID: UInt32 = 0
        let status = unsafe rasm_sls_window_create(
            connectionID,
            frame,
            Int32(NSWindow.BackingStoreType.buffered.rawValue),
            &createdID,
        )
        guard status == CGError.success.rawValue, createdID != 0 else { return nil }
        guard let context = rasm_ca_context_create(connectionID, nil) else {
            _ = rasm_sls_window_release(connectionID, createdID)
            return nil
        }
        _ = rasm_ca_context_color_space_set(context, CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3))
        skyLightWindowID = createdID
        skyLightWindowFrame = frame
        caContext = context
        return createdID
    }

    private func ensureFastLayer(bounds: CGRect) -> CALayer {
        if let hostLayer {
            hostLayer.frame = bounds
            hostLayer.contentsScale = backingScale
            return hostLayer
        }
        let layer = CALayer()
        layer.frame = bounds
        layer.contentsScale = backingScale
        hostLayer = layer
        return layer
    }

    private func configureFastLayer(
        _ layer: CALayer,
        bounds: CGRect,
        radii: BezelRadii,
        color: CGColor,
        useLayerRim: Bool,
    ) {
        let localBounds = CGRect(origin: .zero, size: bounds.size)
        layer.frame = localBounds
        if useLayerRim {
            shapeLayer?.removeFromSuperlayer()
            shapeLayer = nil
            let spiRadii = OverlayCornerRadii(
                top_leading: radii.topLeading,
                top_trailing: radii.topTrailing,
                bottom_trailing: radii.bottomTrailing,
                bottom_leading: radii.bottomLeading,
            )
            if rasm_layer_rim_set(layer, spiRadii, color, Double(configuration.thickness), 1) {
                return
            }
        }
        let shape = shapeLayer ?? CAShapeLayer()
        shape.frame = localBounds
        shape.fillColor = nil
        shape.strokeColor = color
        shape.lineWidth = configuration.thickness
        let inset = configuration.thickness * 0.5
        let pathRect = localBounds.insetBy(dx: inset, dy: inset)
        let averageRadius = (radii.topLeading + radii.topTrailing + radii.bottomLeading + radii.bottomTrailing) * 0.25
        shape.path = unsafe CGPath(roundedRect: pathRect, cornerWidth: averageRadius, cornerHeight: averageRadius, transform: nil)
        if shape.superlayer !== layer {
            layer.addSublayer(shape)
        }
        shapeLayer = shape
    }

    private func animateLayerOpacity(_ layer: CALayer, from: Float, to: Float, duration: CFTimeInterval) {
        let animation = CABasicAnimation(keyPath: Self.opacityAnimationKey)
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        layer.opacity = to
        layer.add(animation, forKey: Self.opacityAnimationKey)
    }

    private func tearDownFastSurface() {
        shapeLayer?.removeFromSuperlayer()
        shapeLayer = nil
        hostLayer = nil
        caContext.take().map(rasm_ca_context_invalidate)
        if let windowID = skyLightWindowID.take(), connectionID != 0 {
            _ = rasm_sls_window_release(connectionID, windowID)
        }
        skyLightWindowFrame = nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum FocusBorderGeometry: Sendable {
    private static let glowSigmaExtent: CGFloat = 3

    public static func outerFrame(
        for targetFrame: CGRect,
        thickness: CGFloat,
        alignment: FocusBorderAlignment,
        glowRadius: CGFloat,
    ) -> CGRect {
        let alignmentPad: CGFloat =
            switch alignment {
                case .inside: 0
                case .center: thickness * 0.5
                case .outside: thickness
            }
        let glowPad = glowRadius > 0 ? glowRadius * glowSigmaExtent : 0
        let totalPad = alignmentPad + glowPad
        return targetFrame.insetBy(dx: -totalPad, dy: -totalPad)
    }

    public static func adjustedRadii(
        _ base: BezelRadii,
        thickness: CGFloat,
        alignment: FocusBorderAlignment,
    ) -> BezelRadii {
        let delta: Double =
            switch alignment {
                case .inside: 0
                case .center: Double(thickness * 0.5)
                case .outside: Double(thickness)
            }
        return BezelRadii(
            topLeading: max(0, base.topLeading + delta),
            topTrailing: max(0, base.topTrailing + delta),
            bottomLeading: max(0, base.bottomLeading + delta),
            bottomTrailing: max(0, base.bottomTrailing + delta),
        )
    }

    public static func makePassInput(
        target: FocusBorderTarget,
        outerFrame: CGRect,
        viewport: HUDOverlayViewport,
        context: EffectContext,
        configuration: FocusBorderConfiguration,
        reduceMotion: Bool,
        time: Float,
        progress: Float,
    ) -> FocusBorderPassInput {
        let localBounds = target.frame.flippedTopLeft(in: outerFrame)
        let primary = configuration.primaryColor ?? context.theme.accent
        let secondary = configuration.secondaryColor ?? context.theme.selection
        let glow = configuration.glowColor ?? primary
        let flags: FocusBorderPassFlags = (reduceMotion ? FocusBorderPassFlags.reduceMotion : [])
            .union(context.reduceTransparency ? .reduceTransparency : [])
            .union(configuration.tabbedRail ? .tabbedRail : [])
            .union(configuration.stackedRail ? .stackedRail : [])

        let instance = FocusBorderInstanceInput(
            bounds: localBounds,
            cornerRadii: target.cornerRadii ?? configuration.cornerRadii,
            primaryColor: primary,
            secondaryColor: secondary,
            glowColor: glow,
            thickness: Float(configuration.thickness),
            glowRadius: Float(configuration.glowRadius),
            progress: progress,
            animationSpeed: configuration.animationSpeed,
            railOffset: configuration.railOffset,
            railSpan: configuration.railSpan,
            alignment: configuration.alignment,
            flags: flags,
        )
        return FocusBorderPassInput(
            viewport: viewport,
            instances: [instance],
            time: time,
            hdrBoost: configuration.hdrBoost,
            railWidth: configuration.railWidth,
            sheenWidth: configuration.sheenWidth,
            style: configuration.style,
            flags: flags,
        )
    }

    @MainActor
    fileprivate static func makeCGColor(_ rgba: SIMD4<Float>?, fallback: NSColor) -> CGColor {
        guard let rgba, let space = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) else {
            return fallback.cgColor
        }
        return unsafe CGColor(colorSpace: space, components: [CGFloat(rgba.x), CGFloat(rgba.y), CGFloat(rgba.z), CGFloat(rgba.w)]) ?? fallback.cgColor
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FocusBorderShaderView: View {
    @Environment(\.motionPolicy) private var motionPolicy

    private let target: FocusBorderTarget?
    private let configuration: FocusBorderConfiguration

    public init(
        target: FocusBorderTarget?,
        configuration: FocusBorderConfiguration = .default,
    ) {
        self.target = target
        self.configuration = configuration
    }

    public var body: some View {
        if let target {
            let outerFrame = FocusBorderGeometry.outerFrame(
                for: target.frame,
                thickness: configuration.thickness,
                alignment: configuration.alignment,
                glowRadius: configuration.glowRadius,
            )
            let pass = HUDShaderPass.focusBorder(
                style: configuration.style,
                glowEnabled: configuration.glowRadius > 0,
            )
            HUDMetalCanvas { graph, drawable, drawableSize, timestamp, context, budget throws(MetalPipelineError) in
                let texture = drawable.texture
                let device = texture.device
                guard
                    let pipeline = HUDPipelineRegistry.shared.cachedPipeline(
                        for: pass,
                        pixelFormat: texture.pixelFormat,
                        device: device,
                    )
                else { return }
                let viewport = HUDOverlayViewport(drawableSize: drawableSize, pointSize: outerFrame.size)
                let input = FocusBorderGeometry.makePassInput(
                    target: target,
                    outerFrame: outerFrame,
                    viewport: viewport,
                    context: context,
                    configuration: configuration,
                    reduceMotion: !motionPolicy.permitsSpatialMotion || !budget.permitsShaders,
                    time: Float(timestamp),
                    progress: 1,
                )
                try HUDPasses.encodeFocusBorders(input, pipeline: pipeline, target: texture, into: &graph)
            }
        }
    }
}
