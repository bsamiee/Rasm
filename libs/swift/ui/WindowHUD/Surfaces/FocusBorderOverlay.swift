public import AppKit
public import CoreGraphics
public import Effects
internal import Foundation
public import MetalPipeline
public import Motion
internal import PrivateSPI.SkyLightSession
internal import PrivateSPI.WindowOverlay
public import QuartzCore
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
            default: .fastShapeLayer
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
    public private(set) var target: FocusBorderTarget?
    public private(set) var activeStrategy: FocusBorderRenderStrategy?
    public private(set) var isVisible = false

    private var configuration: FocusBorderConfiguration
    private let capabilities: FocusBorderCapabilities
    private let connectionID: Int32
    private var skyLightWindowID: UInt32?
    private var caContext: CFTypeRef?
    private var hostLayer: CALayer?
    private var shapeLayer: CAShapeLayer?
    private let shaderPanel: SurfacePanel<FocusBorderShaderView>

    public init(
        configuration: FocusBorderConfiguration = .default,
        capabilities: FocusBorderCapabilities = .live,
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping WindowSpaceBinder = { _ in },
    ) {
        self.configuration = configuration
        self.capabilities = capabilities
        self.connectionID = rasm_sls_main_connection_get()
        var profile = PanelArchetype.hud.profile
        profile.level = .floating
        profile.constrainToVisibleFrame = false
        profile.chrome.glassStyle = nil
        profile.chrome.hasShadow = false
        self.shaderPanel = SurfacePanel(
            archetype: .hud,
            profileOverride: profile,
            makePanel: makePanel,
            spaceBinder: spaceBinder,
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
        if let overrideConfiguration {
            configuration = overrideConfiguration
        }
        target = nextTarget
        let strategy = FocusBorderRenderStrategy.select(
            style: configuration.style,
            glowRadius: configuration.glowRadius,
            preferFastPath: configuration.preferFastPath,
            hasRail: configuration.hasRail,
            capabilities: capabilities,
        )
        activeStrategy = strategy
        switch strategy {
            case .fastLayerRim, .fastShapeLayer:
                shaderPanel.dismiss(reason: .programmatic, animated: false)
                if !presentFastSurface(target: nextTarget, useLayerRim: strategy == .fastLayerRim) {
                    presentShaderPanel(target: nextTarget, referenceScreen: referenceScreen)
                }
            case .metalShader:
                tearDownFastSurface()
                presentShaderPanel(target: nextTarget, referenceScreen: referenceScreen)
        }
        isVisible = true
    }

    public func hide(animated: Bool = true) {
        isVisible = false
        target = nil
        activeStrategy = nil
        if let hostLayer, animated, configuration.fadeDuration > 0 {
            animateLayerOpacity(hostLayer, from: 1, to: 0, duration: configuration.fadeDuration)
        }
        tearDownFastSurface()
        shaderPanel.dismiss(reason: .programmatic, animated: animated)
    }

    private func presentFastSurface(target nextTarget: FocusBorderTarget, useLayerRim: Bool) -> Bool {
        let radii = nextTarget.cornerRadii ?? configuration.cornerRadii
        let outerBounds = FocusBorderGeometry.outerFrame(
            for: nextTarget.frame,
            thickness: configuration.thickness,
            alignment: configuration.alignment,
            glowRadius: 0,
        )
        let cgColor = FocusBorderGeometry.makeCGColor(
            configuration.primaryColor,
            fallback: NSColor.controlAccentColor,
        )

        if capabilities.hasCAContext, connectionID != 0 {
            let wid = ensureSkyLightWindow(frame: outerBounds)
            guard let wid else { return false }
            let layer = ensureFastLayer(bounds: CGRect(origin: .zero, size: outerBounds.size))
            configureFastLayer(layer, bounds: outerBounds, radii: radii, color: cgColor, useLayerRim: useLayerRim)
            if let caContext {
                _ = rasm_ca_context_layer_set(caContext, layer)
                _ = rasm_sls_window_layer_context_set(connectionID, wid, caContext)
            }
            if configuration.ignoreForScreencapture {
                _ = rasm_sls_window_capture_ignore_set(connectionID, wid, true)
            }
            if configuration.fadeDuration > 0 {
                animateLayerOpacity(layer, from: 0, to: 1, duration: configuration.fadeDuration)
            }
            return true
        }
        return false
    }

    private func presentShaderPanel(target nextTarget: FocusBorderTarget, referenceScreen: NSScreen?) {
        let outerBounds = FocusBorderGeometry.outerFrame(
            for: nextTarget.frame,
            thickness: configuration.thickness,
            alignment: configuration.alignment,
            glowRadius: configuration.glowRadius,
        )
        shaderPanel.updateContent(FocusBorderShaderView(target: nextTarget, configuration: configuration))
        if shaderPanel.isPresented {
            shaderPanel.updateFrame(at: .frame(outerBounds), size: outerBounds.size, referenceScreen: referenceScreen)
        } else {
            shaderPanel.show(at: .frame(outerBounds), size: outerBounds.size, referenceScreen: referenceScreen)
        }
        if let panelWindow = shaderPanel.panelWindow {
            if configuration.ignoreForScreencapture, panelWindow.windowNumber > 0, connectionID != 0 {
                _ = rasm_sls_window_capture_ignore_set(connectionID, UInt32(panelWindow.windowNumber), true)
            }
            if let relativeID = nextTarget.relativeWindowID, relativeID != kCGNullWindowID {
                let orderedWithWM =
                    capabilities.hasWindowManagementOrdering
                    && rasm_wm_window_order_relative(panelWindow, 1, relativeID)
                if !orderedWithWM {
                    panelWindow.order(.above, relativeTo: Int(relativeID))
                }
            }
        }
    }

    private func ensureSkyLightWindow(frame: CGRect) -> UInt32? {
        if let skyLightWindowID {
            return skyLightWindowID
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
        caContext = context
        return createdID
    }

    private func ensureFastLayer(bounds: CGRect) -> CALayer {
        if let hostLayer {
            hostLayer.frame = bounds
            return hostLayer
        }
        let layer = CALayer()
        layer.frame = bounds
        layer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2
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
        shape.path = CGPath(roundedRect: pathRect, cornerWidth: averageRadius, cornerHeight: averageRadius, transform: nil)
        if shape.superlayer !== layer {
            layer.addSublayer(shape)
        }
        shapeLayer = shape
    }

    private func animateLayerOpacity(_ layer: CALayer, from: Float, to: Float, duration: CFTimeInterval) {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        layer.opacity = to
        layer.add(animation, forKey: "opacity")
    }

    private func tearDownFastSurface() {
        shapeLayer?.removeFromSuperlayer()
        shapeLayer = nil
        hostLayer = nil
        if let caContext {
            rasm_ca_context_invalidate(caContext)
            self.caContext = nil
        }
        if let skyLightWindowID, connectionID != 0 {
            _ = rasm_sls_window_release(connectionID, skyLightWindowID)
            self.skyLightWindowID = nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum FocusBorderGeometry: Sendable {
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
        let glowPad = glowRadius > 0 ? glowRadius * 3 : 0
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
        let localBounds = CGRect(
            x: target.frame.minX - outerFrame.minX,
            y: outerFrame.maxY - target.frame.maxY,
            width: target.frame.width,
            height: target.frame.height,
        )
        let primary = configuration.primaryColor ?? context.theme.accent
        let secondary = configuration.secondaryColor ?? context.theme.selection
        let glow = configuration.glowColor ?? primary
        let flags: FocusBorderPassFlags = [
            reduceMotion ? .reduceMotion : [],
            context.reduceTransparency ? .reduceTransparency : [],
            configuration.tabbedRail ? .tabbedRail : [],
            configuration.stackedRail ? .stackedRail : [],
        ].reduce(into: FocusBorderPassFlags()) { partial, flag in partial.formUnion(flag) }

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
        Group {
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
                HUDMetalCanvas(configuration: HUDPasses.makeSurfaceConfiguration()) { graph, drawable, drawableSize, timestamp, context, budget throws(MetalPipelineError) in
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
}
