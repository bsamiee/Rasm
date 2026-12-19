internal import Algorithms
public import Color
public import CoreGraphics
public import EffectsLayout
internal import ImagingLayout
internal import Interface
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LightFunction: String, EffectFunction {
    case bloom
    case halation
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
        case .bloom, .halation, .godRays, .rimLight, .layerStyles, .radiance, .indirectLight: .layerEffect
        }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public enum LightingEffect: DrawnEffect {
    public struct FlareAppearance: Equatable, Sendable {
        public struct Stage: Equatable, Sendable {
            public var gain: Float
            public let spectrum: ColorGradient
            fileprivate let samples: [SIMD4<Float>]

            public init(spectrum: ColorGradient, gain: Float = 1, sampleCount: Int = 65) {
                self.gain = gain
                self.spectrum = spectrum
                let last = spectrum.stops.count == 1 ? 0 : min(max(2, sampleCount), 4097) - 1
                samples =
                    spectrum.stops.isEmpty
                    ? []
                    : (0...last).map { index in
                        let color = spectrum.color(at: Double(index) / Double(max(last, 1))) ?? .clear
                        let opacity = Float(color.alpha)
                        return SIMD4(SIMD3<Float>(color.linear(.sRGB)) * opacity, opacity)
                    }
            }

            public static let hotspot = Self(spectrum: linear([SIMD3(1, 0.96, 0.88), SIMD3(1, 0.72, 0.38)]), gain: exp2(1.4))
            public static let starburst = Self(spectrum: linear([SIMD3(1, 0.94, 0.84), SIMD3(0.78, 0.88, 1)]), gain: exp2(0.3))
            public static let bar = Self(spectrum: linear([SIMD3(0.58, 0.86, 1), SIMD3(0.14, 0.42, 1)]), gain: exp2(-0.3))
            public static let ring = Self(spectrum: linear([SIMD3(0.82, 0.90, 1)]), gain: exp2(-3.3))
            public static let ghosts = Self(spectrum: linear([SIMD3(0.26, 0.82, 0.78), SIMD3(0.74, 0.32, 0.92), SIMD3(1, 0.58, 0.22)]), gain: exp2(-3.35))

            private static func linear(_ colors: [SIMD3<Double>]) -> ColorGradient {
                let last = Double(max(1, colors.count - 1))
                return ColorGradient(
                    stops: colors.enumerated().map { index, value in .init(color: PerceptualColor(gamut: .sRGB, linear: value), location: Double(index) / last) }, interpolation: .sRGBLinear)
            }
        }

        public var hotspot: Stage
        public var starburst: Stage
        public var bar: Stage
        public var ring: Stage
        public var ghosts: Stage
        public var hotspotSoftness: Float
        public var starburstLength: Float
        public var starburstDensity: Float
        public var starburstSharpness: Float
        public var shimmerRate: Float
        public var barDirection: Angle
        public var ringMagnification: Float
        public var ghostSpan: SIMD2<Float>
        public var ghostVariation: Float
        public var fringe: Float
        public var followsPointer: Bool

        public init(
            hotspot: Stage = .hotspot, starburst: Stage = .starburst, bar: Stage = .bar, ring: Stage = .ring, ghosts: Stage = .ghosts, hotspotSoftness: Float = 1.0 / 3, starburstLength: Float = 0.5,
            starburstDensity: Float = 30, starburstSharpness: Float = 3, shimmerRate: Float = 0, barDirection: Angle = .degrees(90), ringMagnification: Float = 0,
            ghostSpan: SIMD2<Float> = SIMD2(0.6, -1.4), ghostVariation: Float = 0.72, fringe: Float = 0.055, followsPointer: Bool = true
        ) {
            self.hotspot = hotspot
            self.starburst = starburst
            self.bar = bar
            self.ring = ring
            self.ghosts = ghosts
            self.hotspotSoftness = hotspotSoftness
            self.starburstLength = starburstLength
            self.starburstDensity = starburstDensity
            self.starburstSharpness = starburstSharpness
            self.shimmerRate = shimmerRate
            self.barDirection = barDirection
            self.ringMagnification = ringMagnification
            self.ghostSpan = ghostSpan
            self.ghostVariation = ghostVariation
            self.fringe = fringe
            self.followsPointer = followsPointer
        }

        fileprivate var sampled: (spectra: FlareSpectra, colors: [SIMD4<Float>]) {
            let ramps = [hotspot, starburst, bar, ring, ghosts].map(\.samples)
            let sizes = ramps.map(\.count)
            let starts = sizes.reductions(0, +)
            let records = zip(starts, sizes).map { first, count in FlareRamp(first: UInt32(first), count: UInt32(count), offset: 0) }
            return (FlareSpectra(hotspot: records[0], starburst: records[1], bar: records[2], ring: records[3], ghosts: records[4]), ramps.flatMap(\.self))
        }
    }

    public struct LayerStyles: Equatable, Sendable {
        public struct Glow: Equatable, Sendable {
            public var radius: CGFloat
            public var opacity: CGFloat
            public var color: Color?
            public var falloff: Float

            public init(radius: CGFloat, opacity: CGFloat = 1, color: Color? = nil, falloff: Float = 1) {
                self.radius = radius
                self.opacity = opacity
                self.color = color
                self.falloff = falloff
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
            public var width: CGFloat
            public var position: StrokePosition
            public var color: Color?

            public init(width: CGFloat, position: StrokePosition = .center, color: Color? = nil) {
                self.width = width
                self.position = position
                self.color = color
            }
        }

        public struct Bevel: Equatable, Sendable {
            public var depth: CGFloat
            public var highlight: Color?
            public var shade: Color?
            public var opacity: CGFloat
            public var falloff: Float

            public init(depth: CGFloat, highlight: Color? = nil, shade: Color? = nil, opacity: CGFloat = 1, falloff: Float = 1) {
                self.depth = depth
                self.highlight = highlight
                self.shade = shade
                self.opacity = opacity
                self.falloff = falloff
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
        public var lighting: MaterialLighting

        public init(
            shadow: Shadow? = nil, inset: Shadow? = nil, insetMode: InsetMode = .shadow, outerGlow: Glow? = nil, innerGlow: Glow? = nil, stroke: Stroke? = nil, bevel: Bevel? = nil,
            lighting: MaterialLighting = .init()
        ) {
            self.shadow = shadow
            self.inset = inset
            self.insetMode = insetMode
            self.outerGlow = outerGlow
            self.innerGlow = innerGlow
            self.stroke = stroke
            self.bevel = bevel
            self.lighting = lighting
        }

        public static let glowing = Self(outerGlow: Glow(radius: 6, opacity: 0.65), innerGlow: Glow(radius: 6, opacity: 0.25))

        fileprivate var authoredColors: [Color?] { [shadow?.blur.color, inset?.blur.color, outerGlow?.color, innerGlow?.color, stroke?.color, bevel?.highlight, bevel?.shade] }

        fileprivate func colors(in context: EffectContext) -> [SIMD4<Float>] {
            let glow = { (glow: Glow?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>) in context.resolveColor(glow?.color, fallback: fallback, opacity: min(max(glow?.opacity ?? 0, 0), 1)) }
            return [
                glow(shadow?.blur, \.shadow), glow(inset?.blur, \.shadow), glow(outerGlow, \.accent), glow(innerGlow, \.primaryInk),
                stroke.map { style in context.resolveColor(style.color, fallback: \.border) } ?? .zero,
                bevel.map { style in context.resolveColor(style.highlight, fallback: \.primaryInk, opacity: min(max(style.opacity, 0), 1)) } ?? .zero,
                bevel.map { style in context.resolveColor(style.shade, fallback: \.shadow, opacity: min(max(style.opacity, 0), 1)) } ?? .zero
            ]
        }

        fileprivate func record(scale: Double, taps: Int = 0) -> LayerStylesRecord {
            let flags: LayerEffectFlags = [
                shadow == nil ? [] : .dropShadow, inset == nil || insetMode == .satin ? [] : .innerShadow, inset == nil || insetMode == .shadow ? [] : .satin, outerGlow == nil ? [] : .outerGlow,
                innerGlow == nil ? [] : .innerGlow, stroke == nil ? [] : .stroke, bevel == nil ? [] : .bevel
            ]
            let radius: (CGFloat?) -> Float = { value in Float(max(0, value ?? 0) * scale) }
            let vector: (CGSize?) -> SIMD2<Float> = { value in SIMD2(Float((value?.width ?? 0) * scale), Float((value?.height ?? 0) * scale)) }
            func profile(_ value: Float?) -> Float { value.map { $0.isFinite ? min(max($0, Float.ulpOfOne), 16) : 1 } ?? 1 }
            return LayerStylesRecord(
                dropShadowOffset: vector(shadow?.offset), innerShadowOffset: vector(inset?.offset), facing: Self.facing(lighting), dropShadowRadius: radius(shadow?.blur.radius),
                innerShadowRadius: radius(inset?.blur.radius), outerGlowRadius: radius(outerGlow?.radius), innerGlowRadius: radius(innerGlow?.radius), strokeWidth: radius(stroke?.width),
                bevelDepth: radius(bevel?.depth), strokePosition: stroke?.position ?? .center, flags: flags, drop_shadow_falloff: profile(shadow?.blur.falloff),
                inner_shadow_falloff: profile(inset?.blur.falloff), outer_glow_falloff: profile(outerGlow?.falloff), inner_glow_falloff: profile(innerGlow?.falloff),
                bevel_falloff: profile(bevel?.falloff), taps: Float(taps))
        }

        fileprivate static func facing(_ lighting: MaterialLighting) -> SIMD2<Float> {
            let heading = lighting.lights.first.map { SIMD2($0.direction.x, $0.direction.y) } ?? .zero
            let length = hypot(heading.x, heading.y)
            return length > 0 ? heading / length : .zero
        }

        fileprivate func encode(
            source: any MTLTexture, destination: any MTLTexture, scale: Double, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
            let (width, height) = (source.width, source.height)
            try RenderingError.require(width < Int(Int16.max) && height < Int(Int16.max), .parameters)
            let (field, offsets, sites) = try session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                (
                    try allocator.texture(width: width, height: height, pixelFormat: .rgba32Float, label: "Effects.LayerStyles.Field"),
                    try allocator.buffer(of: SIMD2<UInt16>.self, count: width * height, label: "Effects.LayerStyles.Offsets"),
                    try allocator.buffer(of: SIMD2<UInt16>.self, count: 2 * width * height, label: "Effects.LayerStyles.Sites")
                )
            }
            let edges = EdtRecord(width: UInt32(width), height: UInt32(height), alphaThreshold: 0.5, invertMask: 0)
            let lines: (Int) -> Pass.Grid = { count in .threads(MTLSize(width: count, height: 2, depth: 1)) }
            let palette = colors(in: context).map { color in EffectContext.convertLinearDisplayP3(color, to: .extendedLinearSRGB) }
            let formats = LightJoinRecord(
                source: context.destination.stored(in: source.pixelFormat).displayEncoding, destination: context.destination.stored(in: destination.pixelFormat).displayEncoding, intensity: 1, core: 0,
                occlusion: 0)
            try EffectLibrary.encode(
                [
                    EffectLibrary.pass("edt_row_pass", textures: [source], buffers: [.value(edges), .buffer(offsets)], grid: lines(height)),
                    EffectLibrary.pass("edt_col_pass", textures: [field], buffers: [.value(edges), .buffer(offsets), .buffer(sites)], grid: lines(width)),
                    EffectLibrary.pass("image_layer_styles", textures: [destination, source, field], buffers: [.value(record(scale: scale)), .array(palette), .value(formats)])
                ], into: &graph, label: "Effects.LayerStyles")
        }
    }

    case bloom(
        thresholdStops: CGFloat? = nil, intensity: CGFloat = 0.12, radius: CGFloat = 0.5, knee: CGFloat = 0, tint: Color? = .white, falloff: CGFloat = 0.25, core: CGFloat = 1, from: Coverage = .whole)
    case halation(
        radius: CGFloat = 12.8 / 1080, strength: CGFloat = 0.24, threshold: Float = 0.65, knee: Float = 0.15, layers: SIMD3<Float> = SIMD3(1, 0.35, 0), tint: Color = .white, from: Coverage = .whole)
    case lensFlare(
        lightOrigin: UnitPoint = UnitPoint(x: 0.3, y: 0.4), intensity: CGFloat = 1, streakScale: CGFloat = 0.486 * 16 / 9, primaryTint: Color? = nil, ghostTint: Color? = nil,
        ringWidth: CGFloat = 0.02 * 16 / 9, barFalloff: CGFloat = 2, ghostSpacing: CGFloat = 1.45, hotspotRadius: CGFloat = 0.03 * 16 / 9, barWidth: CGFloat = 0.004 * 16 / 9,
        ringRadius: CGFloat = 1 / 2.1, ghostRadius: CGFloat = 0.03 * 16 / 9, ghostSoftness: CGFloat = 0.55, ghosts: Int = 7, iris: Aperture = Aperture(blades: 6, rotation: .degrees(60), roundness: 0),
        seed: UInt32 = 0, appearance: FlareAppearance = FlareAppearance())
    case godRays(
        lightOrigin: UnitPoint = .center, density: CGFloat = 1, decay: CGFloat = 1, weight: CGFloat = 0.55, tint: Color? = .white, thresholdStops: CGFloat = CGFloat(log2(0.6)), falloff: CGFloat = 2,
        from: Coverage = .whole)
    case rimLight(width: CGFloat = 4, angle: Angle = .degrees(-45), intensity: CGFloat = 0.85, color: Color? = nil)
    case layerStylesSDF(LayerStyles = .glowing)
    case backlitIconTile(
        cornerRadius: CGFloat = 14, glowFalloff: CGFloat = 10, glowStrength: CGFloat = 0.5, glowColor: Color? = nil, tileColor: Color? = nil, fill: CGFloat = 0.92, rounding: CGFloat = 0.42,
        lighting: MaterialLighting = .init())
    case ambientWash(
        primaryColor: Color? = nil, secondaryColor: Color? = nil, speed: CGFloat = 0.5, intensity: CGFloat = 0.25, first: UnitPoint = .topLeading, second: UnitPoint = .bottomTrailing,
        drift: CGFloat = 0.18, falloff: CGFloat = 2)
    case radianceCascades(reach: CGFloat = 32, intensity: CGFloat = 0.65, emissionThreshold: CGFloat = 0.55, falloff: CGFloat = 0.08, probeSpacing: Int = 4, levels: Int = 2)
    case indirectLighting(radius: CGFloat = 14, aoStrength: CGFloat = 0.45, bounceStrength: CGFloat = 0.35, falloff: CGFloat = 0.08, probeSpacing: Int = 4, levels: Int = 2)

    public var drivers: EffectDriver {
        switch self {
        case .ambientWash(_, _, let speed, _, _, _, let drift, _): speed * drift != 0 ? .clock : []
        case .lensFlare(_, _, _, _, _, _, _, _, _, _, _, _, _, _, _, _, let appearance):
            (appearance.followsPointer ? EffectDriver.hover : []).union(appearance.shimmerRate != 0 && appearance.starburst.gain > 0 ? .clock : [])
        case .bloom(_, _, _, _, _, _, _, let coverage), .halation(_, _, _, _, _, _, let coverage), .godRays(_, _, _, _, _, _, _, let coverage): coverage.drivers
        case .rimLight, .layerStylesSDF, .backlitIconTile, .radianceCascades, .indirectLighting: []
        }
    }

    public var authoredColors: Set<Color> {
        let colors: [Color?] =
            switch self {
            case .bloom(_, _, _, _, let tint, _, _, _), .godRays(_, _, _, _, let tint, _, _, _): [tint]
            case .halation(_, _, _, _, _, let tint, _): [tint]
            case .rimLight(_, _, _, let tint): [tint]
            case .lensFlare(_, _, _, let first, let second, _, _, _, _, _, _, _, _, _, _, _, _): [first, second]
            case .backlitIconTile(_, _, _, let first, let second, _, _, _), .ambientWash(let first, let second, _, _, _, _, _, _): [first, second]
            case .layerStylesSDF(let styles): styles.authoredColors
            case .radianceCascades, .indirectLighting: []
            }
        return Set(colors.compactMap(\.self))
    }

    // --- [DRAWING]

    public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
        let scale = Float(budget.sampleScale)
        let shortSide = Float(max(1, min(size.width, size.height)))
        let square: (Float) -> CGSize = { side in CGSize(width: CGFloat(side), height: CGFloat(side)) }
        switch self {
        case .bloom(let threshold, let intensity, let radius, let knee, let tint, let falloff, let core, let coverage):
            let record = BloomRecord(
                source: Self.source(threshold.map { Float(exp2($0)) } ?? 0, knee: Float(knee), coverage: coverage, context: context), radius: max(Float(radius) * shortSide * scale, 0),
                intensity: Float(max(0, intensity)), taps: Float(budget.maxBlurTaps + 4), falloff: Float(min(max(0, falloff), 8)), core: Float(max(core, 0)))
            return EffectDraw(LightFunction.bloom, record, colors: [context.resolveColor(tint, fallback: \.primaryInk)], images: [coverage.picture?.image], reach: square(record.radius))
        case .halation(let radius, let strength, let threshold, let knee, let layers, let tint, let coverage):
            let shares = pointwiseMin(pointwiseMax(layers, .zero), SIMD3(repeating: 1))
            let record = HalationRecord(
                source: Self.source(threshold, knee: knee, coverage: coverage, context: context), layers: SIMD4(shares.x, shares.y, shares.z, 0), radius: max(Float(radius) * shortSide * scale, 0),
                strength: Float(max(0, strength)), taps: Float(budget.maxBlurTaps + 4))
            return EffectDraw(LightFunction.halation, record, colors: [context.resolveRGBA(tint)], images: [coverage.picture?.image], reach: square(record.radius * max(shares.x, shares.y, shares.z)))
        case .lensFlare(
            let lightOrigin, let intensity, let streakScale, let primaryTint, let ghostTint, let ringWidth, let barFalloff, let ghostSpacing, let hotspot, let barWidth, let ringRadius,
            let ghostRadius, let ghostSoftness, let ghosts, let iris, let seed, let appearance):
            let origin = appearance.followsPointer && context.interaction.isActive ? context.interaction.normalizedLocation : CGPoint(x: lightOrigin.x, y: lightOrigin.y)
            let coatings = appearance.sampled
            let direction = appearance.barDirection.radians
            let record = LensFlareRecord(
                iris: iris.record, origin: SIMD2(Float(origin.x), Float(origin.y)), bar_direction: SIMD2(Float(cos(direction)), Float(sin(direction))), ghost_span: appearance.ghostSpan,
                spectra: coatings.spectra, intensity: Float(max(0, intensity)), hotspotRadius: Float(max(0, hotspot)), barLength: Float(max(0, streakScale)), barWidth: Float(max(0, barWidth)),
                barFalloff: Float(max(0, barFalloff)), ringRadius: Float(max(0, ringRadius)), ringWidth: Float(max(0, ringWidth)), ghostSpacing: Float(max(0.01, ghostSpacing)),
                ghostRadius: Float(max(0, ghostRadius)), ghostSoftness: Float(max(0, ghostSoftness)), ghosts: Int32(min(max(0, ghosts), 64)), seed: seed, hotspot_gain: max(0, appearance.hotspot.gain),
                starburst_gain: max(0, appearance.starburst.gain), bar_gain: max(0, appearance.bar.gain), ring_gain: max(0, appearance.ring.gain), ghost_gain: max(0, appearance.ghosts.gain),
                hotspot_softness: max(0, appearance.hotspotSoftness), starburst_length: max(0, appearance.starburstLength), starburst_density: max(0, appearance.starburstDensity),
                starburst_sharpness: max(0, appearance.starburstSharpness), shimmer: Float(context.time) * appearance.shimmerRate, ring_magnification: appearance.ringMagnification,
                ghost_variation: min(max(0, appearance.ghostVariation), 1), fringe: appearance.fringe)
            return EffectDraw(LightFunction.lensFlare, record, payload: Data(elements: coatings.colors), colors: [context.resolveRGBA(primaryTint ?? .white), context.resolveRGBA(ghostTint ?? .white)])
        case .godRays(let origin, let density, let decay, let weight, let tint, let threshold, let falloff, let coverage):
            let record = Self.shafts(origin: origin, density: density, decay: decay, weight: weight, threshold: threshold, falloff: falloff, coverage: coverage, context: context, budget: budget)
            let span = CGFloat(record.density)
            let reach = CGSize(width: size.width * max(abs(origin.x), abs(1 - origin.x)) * span, height: size.height * max(abs(origin.y), abs(1 - origin.y)) * span)
            return EffectDraw(LightFunction.godRays, record, colors: [context.resolveColor(tint, fallback: \.primaryInk)], images: [coverage.picture?.image], reach: reach)
        case .rimLight(let width, let angle, let intensity, let color):
            let record = RimLightRecord(facing: SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))), width: max(Float(min(max(width, 1), 16)) * scale, 1), intensity: Float(max(0, intensity)))
            return EffectDraw(LightFunction.rimLight, record, colors: [context.resolveColor(color, fallback: \.primaryInk)], reach: square(record.width))
        case .layerStylesSDF(let styles):
            let record = styles.record(scale: budget.sampleScale, taps: budget.maxBlurTaps)
            let radius = max(record.outerGlowRadius, record.innerGlowRadius, record.strokeWidth, record.bevelDepth)
            let shadow = pointwiseMax(record.dropShadowOffset, -record.dropShadowOffset) + record.dropShadowRadius
            let inset = pointwiseMax(record.innerShadowOffset, -record.innerShadowOffset) + record.innerShadowRadius
            let reach = pointwiseMax(SIMD2(repeating: radius), pointwiseMax(shadow, inset))
            return EffectDraw(LightFunction.layerStyles, record, colors: styles.colors(in: context), reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
        case .backlitIconTile(let cornerRadius, let falloff, let strength, let glowColor, let tileColor, let fill, let rounding, let lighting):
            let record = BacklitTileRecord(
                facing: LayerStyles.facing(lighting), radius: Float(max(0, cornerRadius)), falloff: Float(max(context.pixelLength, falloff)), strength: Float(max(0, strength)),
                fill: Float(min(max(fill, 0), 1)), rounding: Float(min(max(rounding, 0), 1)))
            return EffectDraw(LightFunction.backlitTile, record, colors: [context.resolveColor(glowColor, fallback: \.accent), context.resolveColor(tileColor, fallback: \.canvas)])
        case .ambientWash(let primaryColor, let secondaryColor, let speed, let intensity, let first, let second, let drift, let falloff):
            let phase = context.time * Double(speed)
            let offset = SIMD2(Float(sin(phase)), Float(cos(phase * 0.7))) * Float(drift)
            let record = AmbientWashRecord(
                first: SIMD2(Float(first.x), Float(first.y)) + offset, second: SIMD2(Float(second.x), Float(second.y)) - offset, falloff: Float(max(0, falloff)),
                opacity: Float(min(max(intensity, 0), 1)))
            return EffectDraw(LightFunction.ambientWash, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.surface)])
        case .radianceCascades(let reach, let intensity, let threshold, let falloff, let spacing, let levels):
            let extent = max(Float(reach) * scale, 0)
            let rays = 1 << (2 * min(max(1, levels), 6))
            let steps = min(Float(max(1, budget.maxBlurTaps)), max(1, (extent / Float(max(1, spacing))).rounded(.up)))
            let record = RadianceRecord(
                reach: extent, intensity: Float(max(0, intensity)), threshold: Float(max(threshold, 0)), falloff: Float(max(0, falloff)), rays: UInt32(min(rays, budget.maxBlurTaps + 4)),
                steps: UInt32(steps))
            return EffectDraw(LightFunction.radiance, record, reach: square(record.reach))
        case .indirectLighting(let radius, let occlusion, let bounce, let falloff, _, _):
            let record = IndirectLightRecord(radius: max(Float(radius) * scale, 0), occlusion: Float(min(max(occlusion, 0), 1)), bounce: Float(max(0, bounce)), falloff: Float(max(0, falloff)))
            return EffectDraw(LightFunction.indirectLight, record, reach: square(record.radius))
        }
    }

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: source, image: nil, destination: destination, context: context, budget: budget, session: session, into: &graph) }

    public func encode(source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, into graph: inout PassGraph) throws(RenderingError)
    { try encode(source: source, image: image, destination: destination, context: context, budget: budget, session: ComputeEffectSession(device: graph.commandQueue.device), into: &graph) }

    private func encode(
        source: any MTLTexture, image mask: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        switch self {
        case .layerStylesSDF(let styles):
            let scaled = budget.sampleScale / Double(context.pixelLength)
            try styles.encode(source: source, destination: destination, scale: scaled, context: context, session: session, into: &graph)
        case .rimLight(let width, let angle, let intensity, let color):
            let direction = SIMD3(Float(cos(angle.radians)), Float(sin(angle.radians)), 0)
            let styles = LayerStyles(bevel: .init(depth: width, highlight: color, shade: .clear, opacity: intensity), lighting: .init(lights: [.init(direction: direction, intensity: 1)]))
            try styles.encode(source: source, destination: destination, scale: budget.sampleScale / Double(context.pixelLength), context: context, session: session, into: &graph)
        case .bloom(let threshold, let intensity, let radius, let knee, let tint, let falloff, let core, let coverage):
            let support = Double(radius) * Double(min(source.width, source.height)) * budget.sampleScale
            let extent = Double(max(source.width, source.height))
            let octaves = support.isFinite ? max(0, log2(min(max(1, support), extent)) - 1) : 0
            let levels = Int(ceil(octaves))
            let outermostWeight = levels == 1 ? 1 : Float(1 + octaves - Double(levels))
            let selected = Self.source(threshold.map { Float(exp2($0)) } ?? 0, knee: Float(knee), coverage: coverage, context: context)
            let color = EffectContext.convertLinearDisplayP3(context.resolveColor(tint, fallback: \.primaryInk), to: .extendedLinearSRGB)
            try RenderingError.require(coverage.picture == nil || mask != nil, .requiredInput)
            switch (levels, intensity, color.w) {
            case (...0, _, _), (_, ...0, _), (_, _, ...0): try EffectDraw.unchanged.encode(source: source, destination: destination, context: context, into: &graph)
            default:
                try spread(
                    source: source, mask: mask, selection: selected, destination: destination, intensity: Float(Double(intensity) * min(1, octaves)), core: 1, occlusion: 0,
                    tint: SIMD4(1, 1, 1, color.w), context: context, session: session, into: &graph
                ) { input, output, graph throws(RenderingError) in
                    try graph.encode(
                        ImageOptics.bloom(
                            input, into: output, levels: levels, core: Float(max(0, core)), falloff: Float(min(max(0, falloff), 8)), tint: SIMD3(color.x, color.y, color.z),
                            outermostWeight: outermostWeight))
                    return (output, nil, nil)
                }
            }
        case .halation(let radius, let strength, _, _, let layers, _, let coverage) where radius <= 0 || strength <= 0 || max(layers.x, layers.y, layers.z) <= 0:
            try RenderingError.require(coverage.picture == nil || mask != nil, .requiredInput)
            try EffectDraw.unchanged.encode(source: source, destination: destination, context: context, into: &graph)
        case .halation(let radius, let strength, let threshold, let knee, let layers, let tint, let coverage):
            let shares = pointwiseMin(pointwiseMax(layers, .zero), SIMD3(repeating: 1))
            let selected = Self.source(threshold, knee: knee, coverage: coverage, context: context)
            try RenderingError.require(coverage.picture == nil || mask != nil, .requiredInput)
            try spread(
                source: source, mask: mask, selection: selected, destination: destination, intensity: Float(max(0, strength)), core: 0, occlusion: 0,
                tint: context.resolveLinearSRGB(tint) * SIMD4(shares.x, shares.y, shares.z, 1), context: context, session: session, into: &graph
            ) { input, output, graph throws(RenderingError) in
                let unique = Set([shares.x, shares.y, shares.z].filter { $0 > 0 }).sorted()
                let additional = try session.resources(of: HalationRecord.self, for: (source.width, source.height, unique.count), in: graph) { allocator throws(RenderingError) in
                    try unique.dropFirst().map { _ throws(RenderingError) in try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba16Float, label: "Halation.Layer") }
                }
                let shortSide = CGFloat(min(source.width, source.height)) * context.pixelLength
                let layers = try zip(unique, [output] + additional).map { share, target throws(RenderingError) in
                    let radius = max(0, radius) * shortSide * CGFloat(share)
                    let sigma = Double(radius) * budget.sampleScale / (3 * Double(context.pixelLength))
                    let window = ceil(4 * sigma)
                    switch window {
                    case 0: try graph.encode(.copy(from: input, to: target))
                    case 1... where window <= Double(2 * budget.maxBlurTaps):
                        let reach = Int(window)
                        let weights = (-reach...reach).map { offset in
                            let distance = Double(offset) / sigma
                            return exp(-0.5 * distance * distance)
                        }
                        let total = weights.reduce(0, +)
                        let across = try ImageConvolution(size: SIMD2(Int32(2 * reach + 1), 1), weights: weights.map { Float($0 / total) })
                        let down = try across.transposed
                        let intermediate = try session.resources(of: ImageConvolution.self, for: (input.width, input.height), in: graph) { allocator throws(RenderingError) in
                            try allocator.texture(width: input.width, height: input.height, pixelFormat: .rgba16Float, label: "Halation.Horizontal")
                        }
                        try graph.encode([across.pass(from: input, into: intermediate), down.pass(from: intermediate, into: target)])
                    default:
                        let blur = BlurEffect.gaussian(radius: radius, sigma: radius / 3, edge: .clamp)
                        try blur.encode(
                            source: input, destination: target, context: context.withTime(context.time, destination: .extendedLinearSRGB), budget: budget, session: session.instance(share),
                            into: &graph)
                    }
                    return (share, target)
                }
                let plane = Dictionary(uniqueKeysWithValues: layers)
                return (plane[shares.x] ?? input, plane[shares.y] ?? input, plane[shares.z] ?? input)
            }
        case .radianceCascades(let reach, let intensity, let threshold, let falloff, let spacing, let levels):
            try illuminate(
                source: source, destination: destination, reach: reach, gain: intensity, threshold: threshold, occlusion: 0, falloff: falloff, spacing: spacing, levels: levels, context: context,
                budget: budget, session: session, into: &graph)
        case .indirectLighting(let radius, let occlusion, let bounce, let falloff, let spacing, let levels):
            try illuminate(
                source: source, destination: destination, reach: radius, gain: bounce, threshold: 0, occlusion: occlusion, falloff: falloff, spacing: spacing, levels: levels, context: context,
                budget: budget, session: session, into: &graph)
        case .godRays(let origin, let density, let decay, let weight, let tint, let threshold, let falloff, let coverage):
            try RenderingError.require(coverage.picture == nil || mask != nil, .requiredInput)
            try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
            let record = Self.shafts(origin: origin, density: density, decay: decay, weight: weight, threshold: threshold, falloff: falloff, coverage: coverage, context: context, budget: budget)
            let color = EffectContext.convertLinearDisplayP3(context.resolveColor(tint, fallback: \.primaryInk), to: .extendedLinearSRGB)
            switch (record.weight, color.w) {
            case (...0, _), (_, ...0): try EffectDraw.unchanged.encode(source: source, destination: destination, context: context, into: &graph)
            default:
                let selected = try Self.extracted(source, mask: mask, selection: record.source, context: context, session: session, into: &graph)
                let encodings = (context.destination.stored(in: source.pixelFormat).displayEncoding, context.destination.stored(in: destination.pixelFormat).displayEncoding)
                let pass = EffectLibrary.pass("lighting_shafts", textures: [destination, source, selected], buffers: [.value(record), .value(encodings.0), .value(encodings.1), .value(color)])
                try EffectLibrary.encode([pass], into: &graph, label: "Effects.LightRays")
            }
        case .lensFlare, .backlitIconTile, .ambientWash:
            try draw(in: context.size(of: destination), context: context, budget: budget).encode(source: source, destination: destination, context: context, into: &graph, image: mask)
        }
    }

    private static func source(_ threshold: Float, knee: Float, coverage: Coverage, context: EffectContext, opacity: Float = 0) -> LightSourceRecord {
        LightSourceRecord(coverage: coverage.record(at: context.time), threshold: max(threshold, 0), knee: min(max(knee, 0), max(threshold, 0)), opacity: opacity)
    }

    private static func shafts(
        origin: UnitPoint, density: CGFloat, decay: CGFloat, weight: CGFloat, threshold: CGFloat, falloff: CGFloat, coverage: Coverage, context: EffectContext, budget: EffectBudget
    ) -> GodRaysRecord {
        GodRaysRecord(
            source: source(Float(exp2(threshold)), knee: 0.1, coverage: coverage, context: context), origin: SIMD2(Float(origin.x), Float(origin.y)), density: Float(min(max(density, 0), 1.5)),
            decay: Float(min(max(decay, 0.001), 1)), weight: Float(max(weight, 0)), falloff: Float(max(falloff, 0)), steps: UInt32(2 * (budget.maxBlurTaps + 4)))
    }

    private static func extracted(
        _ source: any MTLTexture, mask: (any MTLTexture)?, selection: LightSourceRecord, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let selected = try session.resources(of: LightSourceRecord.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba16Float, label: "Light.Source")
        }
        try selected.validateWrite(inputs: [source] + [mask].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        let frame = EffectFrameRecord(context, in: source.pixelFormat, size: MemoryLayout<LightSourceRecord>.size)
        let extraction = EffectLibrary.pass("lighting_source", textures: [selected, source, mask], buffers: [.value(frame), .value(selection)])
        try EffectLibrary.encode([extraction], into: &graph)
        return selected
    }

    private func spread(
        source: any MTLTexture, mask: (any MTLTexture)?, selection: LightSourceRecord, destination: any MTLTexture, intensity: Float, core: Float, occlusion: Float, tint: SIMD4<Float>,
        context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph,
        filtering: (any MTLTexture, any MTLTexture, inout PassGraph) throws(RenderingError) -> (first: any MTLTexture, green: (any MTLTexture)?, blue: (any MTLTexture)?)
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let selected = try Self.extracted(source, mask: mask, selection: selection, context: context, session: session, into: &graph)
        let glow = try session.resources(of: LightJoinRecord.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba16Float, label: "Light.Spread")
        }
        let layers = try filtering(selected, glow, &graph)
        let join = LightJoinRecord(
            source: context.destination.stored(in: source.pixelFormat).displayEncoding, destination: context.destination.stored(in: destination.pixelFormat).displayEncoding, intensity: intensity,
            core: core, occlusion: occlusion)
        try EffectLibrary.encode(
            [EffectLibrary.pass("lighting_join", textures: [destination, source, layers.first, selected, layers.green, layers.blue], buffers: [.value(join), .value(tint)])], into: &graph)
    }

    private func illuminate(
        source: any MTLTexture, destination: any MTLTexture, reach: CGFloat, gain: CGFloat, threshold: CGFloat, occlusion: CGFloat, falloff: CGFloat, spacing: Int, levels: Int, context: EffectContext,
        budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let count = min(max(1, levels), 6)
        let range = Float(max(reach, context.pixelLength) / context.pixelLength * budget.sampleScale)
        let interval = max(range, 1) * 3 / Float((1 << (count * 2)) - 1)
        let selection = Self.source(Float(max(threshold, 0)), knee: 0.25, coverage: .whole, context: context, opacity: 1)
        try spread(
            source: source, mask: nil, selection: selection, destination: destination, intensity: Float(max(gain, 0)), core: 0, occlusion: Float(min(max(occlusion, 0), 1)), tint: SIMD4(repeating: 1),
            context: context, session: session, into: &graph
        ) { selected, output, graph throws(RenderingError) in
            try FieldImageEffect.radiance(baseInterval: interval, probeSpacing: max(1, spacing), maximumLevels: count, falloff: Float(max(falloff, 0) * context.pixelLength)).encode(
                source: selected, destination: output, context: context, budget: budget, session: session, into: &graph)
            return (output, nil, nil)
        }
    }
}
