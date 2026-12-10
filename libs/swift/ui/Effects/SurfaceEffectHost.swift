internal import Appearance
internal import CoreGraphics
internal import Foundation
internal import Motion
internal import QuartzCore
public import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func surfaceEffect(
        _ effect: some SurfaceEffect,
        drivers: EffectDriver = [],
        isEnabled: Bool = true,
    ) -> some View {
        modifier(SurfaceEffectHostModifier(effect: effect, drivers: drivers, isEnabled: isEnabled))
    }

    public func surfaceEffects(
        drivers: EffectDriver = [],
        isEnabled: Bool = true,
        @SurfaceEffectBuilder _ effects: () -> some SurfaceEffect,
    ) -> some View {
        modifier(SurfaceEffectHostModifier(effect: effects(), drivers: drivers, isEnabled: isEnabled))
    }
}

extension VisualEffect {
    public func surfaceEffect(
        _ effect: some ColorSurfaceEffect,
        in proxy: GeometryProxy,
        context: EffectContext = .idle,
        budget: EffectBudget = .full,
        isEnabled: Bool = true,
    ) -> some VisualEffect {
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && context.reduceTransparency)
        return self.colorEffect(effect.colorShader(in: proxy.size, context: context, budget: budget), isEnabled: active)
    }

    public func surfaceEffect(
        _ effect: some DistortionSurfaceEffect,
        in proxy: GeometryProxy,
        context: EffectContext = .idle,
        budget: EffectBudget = .full,
        isEnabled: Bool = true,
    ) -> some VisualEffect {
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && context.reduceTransparency)
        let resolved = effect.distortionShader(in: proxy.size, context: context, budget: budget)
        return self.distortionEffect(resolved.shader, maxSampleOffset: resolved.maxSampleOffset, isEnabled: active)
    }

    public func surfaceEffect(
        _ effect: some LayerSurfaceEffect,
        in proxy: GeometryProxy,
        context: EffectContext = .idle,
        budget: EffectBudget = .full,
        isEnabled: Bool = true,
    ) -> some VisualEffect {
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && context.reduceTransparency)
        let resolved = effect.layerShader(in: proxy.size, context: context, budget: budget)
        return self.layerEffect(resolved.shader, maxSampleOffset: resolved.maxSampleOffset, isEnabled: active)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SurfaceEffectHostModifier<Effect: SurfaceEffect>: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.renderActivity) private var renderActivity
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.surfaceInteractionChannel) private var inheritedChannel

    @State private var localChannel = SurfaceInteractionChannel()
    @State private var surfaceSize: CGSize = .zero
    @State private var clockStart: TimeInterval = CACurrentMediaTime()

    let effect: Effect
    let drivers: EffectDriver
    let isEnabled: Bool

    func body(content: Content) -> some View {
        let budget = EffectBudget.resolve(renderActivity: renderActivity, motionPolicy: motionPolicy)
        let permitsClock = (effect.requiresClock || drivers.contains(.clock)) && motionPolicy.permitsAmbientMotion && !budget.isPaused
        let clockRunning = isEnabled && permitsClock && budget.permitsShaders
        let needsLocalChannel = inheritedChannel == nil && (drivers.contains(.hover) || drivers.contains(.drag))
        let channel = inheritedChannel ?? localChannel
        let resolvedTheme = EffectTheme(theme: theme, colorScheme: colorScheme, contrast: colorSchemeContrast, pixelLength: pixelLength)
        let active = isEnabled && budget.permitsShaders && !(effect.degradesOnReduceTransparency && reduceTransparency)
        let isRTL = layoutDirection == .rightToLeft
        let frameInterval: TimeInterval? =
            switch (budget.frameInterval, renderActivity.frameInterval) {
                case (let lhs?, let rhs?): max(lhs, rhs)
                case (let value?, nil), (nil, let value?): value
                case (nil, nil): nil
            }

        TimelineView(.animation(minimumInterval: frameInterval, paused: !clockRunning)) { _ in
            let elapsed = clockRunning ? max(0, CACurrentMediaTime() - clockStart) : 0
            let context = EffectContext(
                interaction: channel.current,
                time: elapsed,
                theme: resolvedTheme,
                colorScheme: colorScheme,
                contrast: colorSchemeContrast,
                pixelLength: pixelLength,
                reduceTransparency: reduceTransparency,
                isRTL: isRTL,
            )
            let passes = active ? effect.resolvedPasses(in: surfaceSize, context: context, budget: budget) : []
            let inlinePasses = passes.compactMap(\.inlinePass)
            let backgroundLayers = passes.compactMap(\.backgroundLayer)
            let overlayLayers = passes.compactMap(\.overlayLayer)

            content
                .modifier(InlinePassQuadModifier(passes: inlinePasses.prefix(4)))
                .modifier(InlinePassQuadModifier(passes: inlinePasses.dropFirst(4).prefix(4)))
                .modifier(InlinePassQuadModifier(passes: inlinePasses.dropFirst(8).prefix(4)))
                .modifier(InlinePassQuadModifier(passes: inlinePasses.dropFirst(12).prefix(4)))
                .background {
                    ProceduralPassStack(layers: backgroundLayers)
                }
                .overlay {
                    ProceduralPassStack(layers: overlayLayers)
                        .allowsHitTesting(false)
                }
        }
        .onGeometryChange(for: CGSize.self) { proxy in
            proxy.size
        } action: { newSize in
            surfaceSize = newSize
        }
        .onContinuousHover(coordinateSpace: .local) { phase in
            guard needsLocalChannel, drivers.contains(.hover), surfaceSize.width > 0, surfaceSize.height > 0 else { return }
            switch phase {
                case .active(let location):
                    let normalized = CGPoint(x: location.x / surfaceSize.width, y: location.y / surfaceSize.height)
                    localChannel.update(SurfaceInteraction(phase: .hovered, normalizedLocation: normalized, velocity: .zero))
                case .ended:
                    localChannel.reset()
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .local)
                .onChanged { value in
                    guard needsLocalChannel, drivers.contains(.drag), surfaceSize.width > 0, surfaceSize.height > 0 else { return }
                    let normalized = CGPoint(x: value.location.x / surfaceSize.width, y: value.location.y / surfaceSize.height)
                    let velocity = CGVector(dx: value.velocity.width, dy: value.velocity.height)
                    localChannel.update(SurfaceInteraction(phase: .dragging, normalizedLocation: normalized, velocity: velocity))
                }
                .onEnded { _ in
                    guard needsLocalChannel, drivers.contains(.drag) else { return }
                    localChannel.reset()
                },
            isEnabled: needsLocalChannel && drivers.contains(.drag),
        )
        .onChange(of: clockRunning, initial: false) { _, running in
            if running {
                clockStart = CACurrentMediaTime()
            }
        }
    }
}

extension EffectPass {
    fileprivate var inlinePass: InlinePass? {
        switch self {
            case .inline(let pass): pass
            case .proceduralLayer: nil
        }
    }

    fileprivate var backgroundLayer: ProceduralLayerPass? {
        switch self {
            case .proceduralLayer(let pass) where pass.placement == .background: pass
            case .inline, .proceduralLayer: nil
        }
    }

    fileprivate var overlayLayer: ProceduralLayerPass? {
        switch self {
            case .proceduralLayer(let pass) where pass.placement == .overlay: pass
            case .inline, .proceduralLayer: nil
        }
    }
}

private struct ProceduralPassStack: View {
    let layers: [ProceduralLayerPass]

    var body: some View {
        switch layers.count {
            case 0: EmptyView()
            case 1: MetalSurface(configuration: layers[0].configuration, encoder: layers[0].encode)
            default:
                ZStack {
                    ForEach(Array(layers.enumerated()), id: \.offset) { _, layer in
                        MetalSurface(configuration: layer.configuration, encoder: layer.encode)
                    }
                }
        }
    }
}

private struct SingleInlinePassModifier: ViewModifier {
    let pass: InlinePass

    func body(content: Content) -> some View {
        switch pass {
            case .color(let shader):
                content.colorEffect(shader)
            case .distortion(let shader, let offset):
                content.distortionEffect(shader, maxSampleOffset: offset)
            case .layer(let shader, let offset):
                content.layerEffect(shader, maxSampleOffset: offset)
        }
    }
}

private struct InlinePassQuadModifier: ViewModifier {
    let passes: ArraySlice<InlinePass>

    func body(content: Content) -> some View {
        let base = passes.startIndex
        switch passes.count {
            case 0:
                content
            case 1:
                content
                    .modifier(SingleInlinePassModifier(pass: passes[base]))
            case 2:
                content
                    .modifier(SingleInlinePassModifier(pass: passes[base]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 1]))
            case 3:
                content
                    .modifier(SingleInlinePassModifier(pass: passes[base]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 1]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 2]))
            default:
                content
                    .modifier(SingleInlinePassModifier(pass: passes[base]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 1]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 2]))
                    .modifier(SingleInlinePassModifier(pass: passes[base + 3]))
        }
    }
}
