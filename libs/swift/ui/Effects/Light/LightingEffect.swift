public import CoreGraphics
internal import EffectsLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LightFunction: String, EffectFunction {
    case bloom
    case lensFlare = "lens_flare"
    case godRays = "god_rays"
    case rimLight = "rim_light"
    case layerStyles = "layer_styles"
    case backlitTile = "backlit_tile"
    case ambientWash = "ambient_wash"
    case radiance
    case indirectLight = "indirect_light"

    var dithersColor: Bool { usage == .colorEffect }
    var usage: Shader.UsageType {
        switch self {
        case .lensFlare, .backlitTile, .ambientWash: .colorEffect
        case .bloom, .godRays, .rimLight, .layerStyles, .radiance, .indirectLight: .layerEffect
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum LightingEffect: DrawnEffect {
    public struct LayerStyles: Equatable, Sendable {
        public struct Glow: Equatable, Sendable {
            public var radius: CGFloat
            public var opacity: CGFloat
            public var color: Color?

            public init(radius: CGFloat, opacity: CGFloat = 1, color: Color? = nil) {
                self.radius = radius
                self.opacity = opacity
                self.color = color
            }
        }

        public struct Shadow: Equatable, Sendable {
            public var blur: Glow
            public var offset: CGSize

            public init(blur: Glow, offset: CGSize) {
                self.blur = blur
                self.offset = offset
            }
        }

        public struct Stroke: Equatable, Sendable {
            public enum Position: Equatable, Sendable {
                case inside
                case center
                case outside
            }

            public var width: CGFloat
            public var position: Position
            public var color: Color?

            public init(width: CGFloat, position: Position = .center, color: Color? = nil) {
                self.width = width
                self.position = position
                self.color = color
            }
        }

        public struct Bevel: Equatable, Sendable {
            public var depth: CGFloat
            public var highlight: Color?
            public var shade: Color?

            public init(depth: CGFloat, highlight: Color? = nil, shade: Color? = nil) {
                self.depth = depth
                self.highlight = highlight
                self.shade = shade
            }
        }

        public enum InsetMode: Equatable, Sendable {
            case shadow
            case satin
            case shadowAndSatin
        }

        public var shadow: Shadow?
        public var inset: Shadow?
        public var insetMode: InsetMode
        public var outerGlow: Glow?
        public var innerGlow: Glow?
        public var stroke: Stroke?
        public var bevel: Bevel?

        public init(shadow: Shadow? = nil, inset: Shadow? = nil, insetMode: InsetMode = .shadow, outerGlow: Glow? = nil, innerGlow: Glow? = nil, stroke: Stroke? = nil, bevel: Bevel? = nil) {
            self.shadow = shadow
            self.inset = inset
            self.insetMode = insetMode
            self.outerGlow = outerGlow
            self.innerGlow = innerGlow
            self.stroke = stroke
            self.bevel = bevel
        }

        public static let glowing = Self(outerGlow: Glow(radius: 6, opacity: 0.65), innerGlow: Glow(radius: 6, opacity: 0.25))

        fileprivate var authoredColors: [Color?] { [shadow?.blur.color, inset?.blur.color, outerGlow?.color, innerGlow?.color, stroke?.color, bevel?.highlight, bevel?.shade] }

        fileprivate func colors(in context: EffectContext) -> [SIMD4<Float>] {
            let glow = { (glow: Glow?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>) in context.resolveColor(glow?.color, fallback: fallback, opacity: min(max(glow?.opacity ?? 0, 0), 1)) }
            return [
                glow(shadow?.blur, \.shadow), glow(inset?.blur, \.shadow), glow(outerGlow, \.accent), glow(innerGlow, \.primaryInk),
                stroke.map { style in context.resolveColor(style.color, fallback: \.border) } ?? .zero, bevel.map { style in context.resolveColor(style.highlight, fallback: \.primaryInk) } ?? .zero,
                bevel.map { style in context.resolveColor(style.shade, fallback: \.shadow) } ?? .zero
            ]
        }

        fileprivate func record(scale: Double) -> LayerStylesRecord {
            let flags: LayerEffectFlags = [
                shadow == nil ? [] : .dropShadow, inset == nil || insetMode == .satin ? [] : .innerShadow, inset == nil || insetMode == .shadow ? [] : .satin, outerGlow == nil ? [] : .outerGlow,
                innerGlow == nil ? [] : .innerGlow, stroke == nil ? [] : .stroke, bevel == nil ? [] : .bevel
            ]
            let strokePosition: StrokePosition =
                switch stroke?.position {
                case .inside: .inside
                case .outside: .outside
                case .center, nil: .center
                }
            let radius: (CGFloat?) -> Float = { value in Float(max(0, value ?? 0) * scale) }
            let vector: (CGSize?) -> SIMD2<Float> = { value in SIMD2(Float((value?.width ?? 0) * scale), Float((value?.height ?? 0) * scale)) }
            return LayerStylesRecord(
                dropShadowOffset: vector(shadow?.offset), innerShadowOffset: vector(inset?.offset), dropShadowRadius: radius(shadow?.blur.radius), innerShadowRadius: radius(inset?.blur.radius),
                outerGlowRadius: radius(outerGlow?.radius), innerGlowRadius: radius(innerGlow?.radius), strokeWidth: radius(stroke?.width), bevelDepth: radius(bevel?.depth),
                strokePosition: strokePosition, flags: flags)
        }

        fileprivate func encode(
            source: any MTLTexture, destination: any MTLTexture, scale: Double, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.validateField(inputs: [source], device: graph.commandQueue.device)
            let (width, height) = (source.width, source.height)
            let (field, offsets, sites) = try session.resources(of: Self.self, for: (width, height), in: graph) { () throws(RenderingError) in
                let pairs = width * height * MemoryLayout<SIMD2<UInt16>>.stride
                return (
                    try session.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Effects.LayerStyles.Field"),
                    try session.makeBuffer(length: pairs, options: .storageModePrivate, label: "Effects.LayerStyles.Offsets"),
                    try session.makeBuffer(length: 2 * pairs, options: .storageModePrivate, label: "Effects.LayerStyles.Sites")
                )
            }
            let edges = EdtRecord(width: UInt32(width), height: UInt32(height), alphaThreshold: 0.5, invertMask: 0)
            let lines: (Int) -> Pass.Grid = { count in .threads(MTLSize(width: count, height: 2, depth: 1)) }
            let palette = colors(in: context).map { color in SIMD4<Float16>(EffectDraw.stored(color, in: context, for: destination.pixelFormat)) }
            try EffectLibrary.encode(
                [
                    EffectLibrary.pass("edt_row_pass", textures: [source], buffers: [.value(edges), .buffer(offsets)], grid: lines(height)),
                    EffectLibrary.pass("edt_col_pass", textures: [field], buffers: [.value(edges), .buffer(offsets), .buffer(sites)], grid: lines(width)),
                    EffectLibrary.pass("image_layer_styles", textures: [destination, source, field], buffers: [.value(record(scale: scale)), .array(palette)])
                ], into: &graph, label: "Effects.LayerStyles")
        }
    }

    case bloom(threshold: CGFloat = 0.72, intensity: CGFloat = 0.85, radius: CGFloat = 16, knee: CGFloat = 0.25, tint: Color? = nil)
    case lensFlare(lightOrigin: UnitPoint = UnitPoint(x: 0.25, y: 0.2), intensity: CGFloat = 0.75, streakScale: CGFloat = 1.0, primaryTint: Color? = nil, ghostTint: Color? = nil)
    case godRays(lightOrigin: UnitPoint = .top, density: CGFloat = 0.75, decay: CGFloat = 0.94, weight: CGFloat = 0.12, tint: Color? = nil)
    case rimLight(width: CGFloat = 4, angle: Angle = .degrees(-45), intensity: CGFloat = 0.85, color: Color? = nil)
    case layerStylesSDF(LayerStyles = .glowing)
    case backlitIconTile(cornerRadius: CGFloat = 14, glowFalloff: CGFloat = 10, glowStrength: CGFloat = 0.5, glowColor: Color? = nil, tileColor: Color? = nil)
    case ambientWash(primaryColor: Color? = nil, secondaryColor: Color? = nil, speed: CGFloat = 0.5, intensity: CGFloat = 0.25)
    case radianceCascades(reach: CGFloat = 32, intensity: CGFloat = 0.65, emissionThreshold: CGFloat = 0.55)
    case indirectLighting(radius: CGFloat = 14, aoStrength: CGFloat = 0.45, bounceStrength: CGFloat = 0.35)

    public var drivers: EffectDriver {
        switch self {
        case .ambientWash(_, _, let speed, _): speed > 0 ? .clock : []
        case .lensFlare: .hover
        case .bloom, .godRays, .rimLight, .layerStylesSDF, .backlitIconTile, .radianceCascades, .indirectLighting: []
        }
    }

    public var authoredColors: Set<Color> {
        let colors: [Color?] =
            switch self {
            case .bloom(_, _, _, _, let tint), .godRays(_, _, _, _, let tint), .rimLight(_, _, _, let tint): [tint]
            case .lensFlare(_, _, _, let first, let second), .backlitIconTile(_, _, _, let first, let second), .ambientWash(let first, let second, _, _): [first, second]
            case .layerStylesSDF(let styles): styles.authoredColors
            case .radianceCascades, .indirectLighting: []
            }
        return Set(colors.compactMap(\.self))
    }

    // --- [DRAWING]

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let square: (Float) -> CGSize = { side in CGSize(width: CGFloat(side), height: CGFloat(side)) }
        switch self {
        case .bloom(let threshold, let intensity, let radius, let knee, let tint):
            let record = BloomRecord(
                threshold: Float(min(max(threshold, 0), 2)), knee: Float(max(0.1, knee)), radius: max(Float(min(max(radius, 1), 48)) * scale, 1), intensity: Float(max(0, intensity)),
                taps: Float(budget.maxBlurTaps + 4))
            return EffectDraw(LightFunction.bloom, record, colors: [context.resolveColor(tint, fallback: \.primaryInk)], reach: square(record.radius))
        case .lensFlare(let lightOrigin, let intensity, let streakScale, let primaryTint, let ghostTint):
            let origin = context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: lightOrigin.x, y: lightOrigin.y)
            let record = LensFlareRecord(origin: SIMD2(Float(origin.x), Float(origin.y)), intensity: Float(max(0, intensity)), streak: Float(max(0.1, streakScale)))
            return EffectDraw(LightFunction.lensFlare, record, colors: [context.resolveColor(primaryTint, fallback: \.primaryInk), context.resolveColor(ghostTint, fallback: \.accent)])
        case .godRays(let origin, let density, let decay, let weight, let tint):
            let record = GodRaysRecord(
                origin: SIMD2(Float(origin.x), Float(origin.y)), density: Float(min(max(density, 0.1), 1.5)), decay: Float(min(max(decay, 0.75), 0.99)),
                weight: Float(min(max(weight, 0), 0.4)) * scale, steps: UInt32(budget.maxBlurTaps + 4))
            let span = CGFloat(record.density) * 1.125
            let reach = CGSize(width: size.width * max(abs(origin.x), abs(1 - origin.x)) * span, height: size.height * max(abs(origin.y), abs(1 - origin.y)) * span)
            return EffectDraw(LightFunction.godRays, record, colors: [context.resolveColor(tint, fallback: \.primaryInk)], reach: reach)
        case .rimLight(let width, let angle, let intensity, let color):
            let record = RimLightRecord(facing: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), width: max(Float(min(max(width, 1), 16)) * scale, 1), intensity: Float(max(0, intensity)))
            return EffectDraw(LightFunction.rimLight, record, colors: [context.resolveColor(color, fallback: \.primaryInk)], reach: square(record.width))
        case .layerStylesSDF(let styles):
            let record = styles.record(scale: budget.sampleScale)
            let radius = max(record.outerGlowRadius, record.innerGlowRadius, record.strokeWidth, record.bevelDepth)
            let shadow = pointwiseMax(record.dropShadowOffset, -record.dropShadowOffset) + record.dropShadowRadius
            let inset = pointwiseMax(record.innerShadowOffset, -record.innerShadowOffset) + record.innerShadowRadius
            let reach = pointwiseMax(SIMD2(repeating: radius), pointwiseMax(shadow, inset))
            return EffectDraw(LightFunction.layerStyles, record, colors: styles.colors(in: context), reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
        case .backlitIconTile(let cornerRadius, let falloff, let strength, let glowColor, let tileColor):
            let record = BacklitTileRecord(radius: Float(max(0, cornerRadius)), falloff: Float(max(4, falloff)), strength: Float(max(0, strength)))
            return EffectDraw(LightFunction.backlitTile, record, colors: [context.resolveColor(glowColor, fallback: \.accent), context.resolveColor(tileColor, fallback: \.canvas)])
        case .ambientWash(let primaryColor, let secondaryColor, let speed, let intensity):
            let record = AmbientWashRecord(phase: Float(context.time * Double(max(0, speed))), opacity: Float(min(max(intensity, 0), 1)))
            return EffectDraw(LightFunction.ambientWash, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.surface)])
        case .radianceCascades(let reach, let intensity, let threshold):
            let record = RadianceRecord(reach: max(Float(min(max(reach, 4), 96)) * scale, 4), intensity: Float(max(0, intensity)), threshold: Float(min(max(threshold, 0), 1.5)))
            return EffectDraw(LightFunction.radiance, record, reach: square(record.reach))
        case .indirectLighting(let radius, let occlusion, let bounce):
            let record = IndirectLightRecord(radius: max(Float(min(max(radius, 2), 36)) * scale, 2), occlusion: Float(min(max(occlusion, 0), 1)), bounce: Float(max(0, bounce)))
            return EffectDraw(LightFunction.indirectLight, record, reach: square(record.radius))
        }
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .layerStylesSDF(let styles):
            let scaled = budget.sampleScale / Double(context.pixelLength)
            try styles.encode(source: source, destination: destination, scale: scaled, context: context, session: session, into: &graph)
        case .bloom, .lensFlare, .godRays, .rimLight, .backlitIconTile, .ambientWash, .radianceCascades, .indirectLighting:
            try encode(source: source, image: nil, destination: destination, context: context, budget: budget, into: &graph)
        }
    }
}
