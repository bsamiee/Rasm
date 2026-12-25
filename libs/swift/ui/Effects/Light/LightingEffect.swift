internal import Algorithms
public import Color
public import CoreGraphics
public import EffectsLayout
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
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

    var usage: Shader.UsageType {
        switch self {
        case .lensFlare, .backlitTile, .ambientWash: .colorEffect
        case .bloom, .halation, .godRays, .rimLight, .layerStyles, .radiance, .indirectLight: .layerEffect
        }
    }

    var dithersColor: Bool { usage == .colorEffect }
}

public enum LightingEffect {
    @MemberwiseInit(.public) public struct FlareAppearance: Equatable, Sendable {
        public struct Stage: Equatable, Sendable {
            public static let hotspot = Self(spectrum: linear([SIMD3(1, 0.96, 0.88), SIMD3(1, 0.72, 0.38)]), gain: exp2(1.4))
            public static let starburst = Self(spectrum: linear([SIMD3(1, 0.94, 0.84), SIMD3(0.78, 0.88, 1)]), gain: exp2(0.3))
            public static let bar = Self(spectrum: linear([SIMD3(0.58, 0.86, 1), SIMD3(0.14, 0.42, 1)]), gain: exp2(-0.3))
            public static let ring = Self(spectrum: linear([SIMD3(0.82, 0.90, 1)]), gain: exp2(-3.3))
            public static let ghosts = Self(spectrum: linear([SIMD3(0.26, 0.82, 0.78), SIMD3(0.74, 0.32, 0.92), SIMD3(1, 0.58, 0.22)]), gain: exp2(-3.35))

            public var gain: Float
            public let spectrum: ColorGradient
            fileprivate let samples: [SIMD4<Float>]

            public init(spectrum: ColorGradient, gain: Float = 1, sampleCount: Int = 65) {
                self.gain = gain
                self.spectrum = spectrum
                let last = spectrum.stops.count == 1 ? 0 : min(max(2, sampleCount), 4097) - 1
                samples = spectrum.stops.isEmpty ? [] : (0...last).map { index in (spectrum.color(at: Double(index) / Double(max(last, 1))) ?? .clear).linearRGBA(.sRGB, premultiplied: true) }
            }

            private static func linear(_ colors: [SIMD3<Double>]) -> ColorGradient {
                ColorGradient(colors: colors.map { color in PerceptualColor(gamut: .sRGB, linear: color) }, interpolation: .linear)
            }
        }

        public var hotspot: Stage = .hotspot
        public var starburst: Stage = .starburst
        public var bar: Stage = .bar
        public var ring: Stage = .ring
        public var ghosts: Stage = .ghosts
        public var hotspotSoftness: Float = 1.0 / 3
        public var starburstLength: Float = 0.5
        public var starburstDensity: Float = 30
        public var starburstSharpness: Float = 3
        public var shimmerRate: Float = 0
        public var barDirection: Angle = .degrees(90)
        public var ringMagnification: Float = 0
        public var ghostSpan: SIMD2<Float> = SIMD2(0.6, -1.4)
        public var ghostVariation: Float = 0.72
        public var fringe: Float = 0.055
        public var followsPointer: Bool = true

        fileprivate var sampled: (spectra: FlareSpectra, colors: [SIMD4<Float>]) {
            let ramps = [hotspot, starburst, bar, ring, ghosts].map(\.samples)
            let sizes = ramps.map(\.count)
            let starts = sizes.reductions(0, +)
            let records = zip(starts, sizes).map { first, count in FlareRamp(first: UInt32(first), count: UInt32(count), offset: 0) }
            return (FlareSpectra(hotspot: records[0], starburst: records[1], bar: records[2], ring: records[3], ghosts: records[4]), ramps.flatMap(\.self))
        }
    }

    @MemberwiseInit(.public) public struct LayerStyles: DrawnEffect {
        @MemberwiseInit(.public) public struct Glow: Equatable, Sendable {
            public var radius: CGFloat
            public var opacity: CGFloat = 1
            public var color: Color? = nil
            public var falloff: Float = 1
        }

        @MemberwiseInit(.public) public struct Shadow: Equatable, Sendable {
            public var blur: Glow
            public var offset: CGSize
        }

        @MemberwiseInit(.public) public struct Stroke: Equatable, Sendable {
            public var width: CGFloat
            public var position: StrokePosition = .center
            public var color: Color? = nil
        }

        @MemberwiseInit(.public) public struct Bevel: Equatable, Sendable {
            public var depth: CGFloat
            public var highlight: Color? = nil
            public var shade: Color? = nil
            public var opacity: CGFloat = 1
            public var falloff: Float = 1
        }

        public enum InsetMode: Equatable, Sendable {
            case shadow
            case satin
            case shadowAndSatin
        }

        public var shadow: Shadow? = nil
        public var inset: Shadow? = nil
        public var insetMode: InsetMode = .shadow
        public var outerGlow: Glow? = nil
        public var innerGlow: Glow? = nil
        public var stroke: Stroke? = nil
        public var bevel: Bevel? = nil
        public var lighting: MaterialLighting = .init()

        public var authoredColors: Set<Color> { .stated(shadow?.blur.color, inset?.blur.color, outerGlow?.color, innerGlow?.color, stroke?.color, bevel?.highlight, bevel?.shade) }

        public func draw(in _: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(taps: budget.maxBlurTaps)
            let radius = max(record.outerGlowRadius, record.innerGlowRadius, record.strokeWidth, record.bevelDepth)
            let shadow = pointwiseMax(record.dropShadowOffset, -record.dropShadowOffset) + record.dropShadowRadius
            let inset = pointwiseMax(record.innerShadowOffset, -record.innerShadowOffset) + record.innerShadowRadius
            let reach = pointwiseMax(SIMD2(repeating: radius), pointwiseMax(shadow, inset))
            return EffectDraw(LightFunction.layerStyles, record, colors: colors(in: context), reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
        }

        private func colors(in context: EffectContext) -> [SIMD4<Float>] {
            let glow = { (glow: Glow?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>) in context.resolveColor(glow?.color, fallback: fallback, opacity: min(max(glow?.opacity ?? 0, 0), 1)) }
            return [
                glow(shadow?.blur, \.shadow), glow(inset?.blur, \.shadow), glow(outerGlow, \.accent), glow(innerGlow, \.primaryInk),
                stroke.map { style in context.resolveColor(style.color, fallback: \.border) } ?? .zero,
                bevel.map { style in context.resolveColor(style.highlight, fallback: \.primaryInk, opacity: min(max(style.opacity, 0), 1)) } ?? .zero,
                bevel.map { style in context.resolveColor(style.shade, fallback: \.shadow, opacity: min(max(style.opacity, 0), 1)) } ?? .zero
            ]
        }

        private func record(scale: Double = 1, taps: Int = 0) -> LayerStylesRecord {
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
                bevelDepth: radius(bevel?.depth), strokePosition: stroke?.position ?? .center, flags: flags, dropShadowFalloff: profile(shadow?.blur.falloff),
                innerShadowFalloff: profile(inset?.blur.falloff), outerGlowFalloff: profile(outerGlow?.falloff), innerGlowFalloff: profile(innerGlow?.falloff), bevelFalloff: profile(bevel?.falloff),
                taps: Float(taps))
        }

        fileprivate static func facing(_ lighting: MaterialLighting) -> SIMD2<Float> {
            let heading = lighting.lights.first.map { SIMD2($0.direction.x, $0.direction.y) } ?? .zero
            let length = hypot(heading.x, heading.y)
            return length > 0 ? heading / length : .zero
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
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
                    EffectLibrary.pass("image_layer_styles", textures: [destination, source, field], buffers: [.value(record(scale: 1 / Double(context.pixelLength))), .array(palette), .value(formats)])
                ], into: &graph, label: "Effects.LayerStyles")
        }
    }

    // --- [EFFECTS]

    @MemberwiseInit(.public) public struct Bloom: DrawnEffect {
        public var thresholdStops: CGFloat? = nil
        public var intensity: CGFloat = 0.12
        public var radius: CGFloat = 0.5
        public var knee: CGFloat = 0
        public var tint: Color? = .white
        public var falloff: CGFloat = 0.25
        public var core: CGFloat = 1
        public var from: Coverage = .whole

        public var drivers: EffectDriver { from.drivers }
        public var authoredColors: Set<Color> { .stated(tint) }

        private func emission(in context: EffectContext) -> LightSourceRecord {
            LightingEffect.emission(thresholdStops.map { stops in Float(exp2(stops)) } ?? 0, knee: Float(knee), coverage: from, context: context)
        }

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = BloomRecord(
                source: emission(in: context), radius: max(Float(radius) * size.shortSide, 0), intensity: Float(max(0, intensity)), taps: Float(budget.maxBlurTaps + 4),
                falloff: Float(min(max(0, falloff), 8)), core: Float(max(core, 0)))
            return EffectDraw(LightFunction.bloom, record, colors: [context.resolveColor(tint, fallback: \.primaryInk)], images: [from.picture(in: size)?.image], reach: .square(record.radius))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget _: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let support = Double(radius) * Double(min(source.width, source.height))
            let extent = Double(max(source.width, source.height))
            let octaves = support.isFinite ? max(0, log2(min(max(1, support), extent)) - 1) : 0
            let levels = Int(ceil(octaves))
            let outermostWeight = levels == 1 ? 1 : Float(1 + octaves - Double(levels))
            let color = EffectContext.convertLinearDisplayP3(context.resolveColor(tint, fallback: \.primaryInk), to: .extendedLinearSRGB)
            try RenderingError.require(!from.readsPicture || image != nil, .requiredInput)
            switch (levels, intensity, color.w) {
            case (...0, _, _), (_, ...0, _), (_, _, ...0): try EffectDraw.unchanged.encode(source: source, destination: destination, context: context, into: &graph)
            default:
                try LightingEffect.spread(
                    source: source, mask: image, selection: emission(in: context), destination: destination, intensity: Float(Double(intensity) * min(1, octaves)), core: 1, occlusion: 0,
                    tint: SIMD4(1, 1, 1, color.w), context: context, session: session, into: &graph
                ) { input, output, graph throws(RenderingError) in
                    try graph.encode(
                        ImageOptics.bloom(
                            input, into: output, levels: levels, core: Float(max(0, core)), falloff: Float(min(max(0, falloff), 8)), tint: SIMD3(color.x, color.y, color.z),
                            outermostWeight: outermostWeight))
                    return (output, nil, nil)
                }
            }
        }
    }

    @MemberwiseInit(.public) public struct Halation: DrawnEffect {
        public var radius: CGFloat = 12.8 / 1080
        public var strength: CGFloat = 0.24
        public var threshold: Float = 0.65
        public var knee: Float = 0.15
        public var layers: SIMD3<Float> = SIMD3(1, 0.35, 0)
        public var tint: Color = .white
        public var from: Coverage = .whole

        public var drivers: EffectDriver { from.drivers }
        public var authoredColors: Set<Color> { [tint] }

        private var shares: SIMD3<Float> { pointwiseMin(pointwiseMax(layers, .zero), SIMD3(repeating: 1)) }

        private func emission(in context: EffectContext) -> LightSourceRecord { LightingEffect.emission(threshold, knee: knee, coverage: from, context: context) }

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let shares = shares
            let record = HalationRecord(
                source: emission(in: context), layers: SIMD4(shares, 0), radius: max(Float(radius) * size.shortSide, 0), strength: Float(max(0, strength)), taps: Float(budget.maxBlurTaps + 4))
            return EffectDraw(LightFunction.halation, record, colors: [context.resolveRGBA(tint)], images: [from.picture(in: size)?.image], reach: .square(record.radius * shares.max()))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let shares = shares
            try RenderingError.require(!from.readsPicture || image != nil, .requiredInput)
            switch radius > 0 && strength > 0 && shares.max() > 0 {
            case false: try EffectDraw.unchanged.encode(source: source, destination: destination, context: context, into: &graph)
            case true:
                try LightingEffect.spread(
                    source: source, mask: image, selection: emission(in: context), destination: destination, intensity: Float(strength), core: 0, occlusion: 0,
                    tint: context.resolveLinearSRGB(tint) * SIMD4(shares, 1), context: context, session: session, into: &graph
                ) { input, output, graph throws(RenderingError) in
                    let unique = Set([shares.x, shares.y, shares.z].filter { $0 > 0 }).sorted()
                    let additional = try session.resources(of: HalationRecord.self, for: (source.width, source.height, unique.count), in: graph) { allocator throws(RenderingError) in
                        try unique.dropFirst().map { _ throws(RenderingError) in
                            try allocator.texture(width: source.width, height: source.height, pixelFormat: .rgba16Float, label: "Halation.Layer")
                        }
                    }
                    let widest = radius * CGFloat(min(source.width, source.height)) * context.pixelLength
                    let layers = try zip(unique, [output] + additional).enumerated().map { layer, entry throws(RenderingError) in
                        let (share, target) = entry
                        try blur(input, into: target, radius: widest * CGFloat(share), layer: layer, context: context, budget: budget, session: session, graph: &graph)
                        return (share, target)
                    }
                    let plane = Dictionary(uniqueKeysWithValues: layers)
                    return (plane[shares.x] ?? input, plane[shares.y] ?? input, plane[shares.z] ?? input)
                }
            }
        }

        private func blur(
            _ input: any MTLTexture, into target: any MTLTexture, radius: CGFloat, layer: Int, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession,
            graph: inout PassGraph
        ) throws(RenderingError) {
            let sigma = Double(radius) / (3 * Double(context.pixelLength))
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
                try BlurEffect.Gaussian(radius: radius, sigma: radius / 3, edge: .clamp).encode(
                    source: input, destination: target, context: context.withTime(context.time, destination: .extendedLinearSRGB), budget: budget, session: session.instance(layer), into: &graph)
            }
        }
    }

    @MemberwiseInit(.public) public struct LensFlare: DrawnEffect {
        public var lightOrigin: UnitPoint = UnitPoint(x: 0.3, y: 0.4)
        public var intensity: CGFloat = 1
        public var streakScale: CGFloat = 0.486 * 16 / 9
        public var primaryTint: Color? = nil
        public var ghostTint: Color? = nil
        public var ringWidth: CGFloat = 0.02 * 16 / 9
        public var barFalloff: CGFloat = 2
        public var ghostSpacing: CGFloat = 1.45
        public var hotspotRadius: CGFloat = 0.03 * 16 / 9
        public var barWidth: CGFloat = 0.004 * 16 / 9
        public var ringRadius: CGFloat = 1 / 2.1
        public var ghostRadius: CGFloat = 0.03 * 16 / 9
        public var ghostSoftness: CGFloat = 0.55
        public var ghosts: Int = 7
        public var iris: Aperture = Aperture(blades: 6, rotation: .degrees(60), roundness: 0)
        public var seed: UInt32 = 0
        public var appearance: FlareAppearance = FlareAppearance()

        public var drivers: EffectDriver {
            (appearance.followsPointer ? EffectDriver.hover : []).union(appearance.shimmerRate != 0 && appearance.starburst.gain > 0 ? .clock : [])
        }
        public var authoredColors: Set<Color> { .stated(primaryTint, ghostTint) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let origin = appearance.followsPointer ? context.interaction.location(resting: lightOrigin) : lightOrigin
            let coatings = appearance.sampled
            let direction = appearance.barDirection.radians
            let record = LensFlareRecord(
                iris: iris.record, origin: SIMD2(Float(origin.x), Float(origin.y)), barDirection: SIMD2(Float(cos(direction)), Float(sin(direction))), ghostSpan: appearance.ghostSpan,
                spectra: coatings.spectra, intensity: Float(max(0, intensity)), hotspotRadius: Float(max(0, hotspotRadius)), barLength: Float(max(0, streakScale)), barWidth: Float(max(0, barWidth)),
                barFalloff: Float(max(0, barFalloff)), ringRadius: Float(max(0, ringRadius)), ringWidth: Float(max(0, ringWidth)), ghostSpacing: Float(max(0.01, ghostSpacing)),
                ghostRadius: Float(max(0, ghostRadius)), ghostSoftness: Float(max(0, ghostSoftness)), ghosts: Int32(min(max(0, ghosts), 64)), seed: seed, hotspotGain: max(0, appearance.hotspot.gain),
                starburstGain: max(0, appearance.starburst.gain), barGain: max(0, appearance.bar.gain), ringGain: max(0, appearance.ring.gain), ghostGain: max(0, appearance.ghosts.gain),
                hotspotSoftness: max(0, appearance.hotspotSoftness), starburstLength: max(0, appearance.starburstLength), starburstDensity: max(0, appearance.starburstDensity),
                starburstSharpness: max(0, appearance.starburstSharpness), shimmer: Float(context.time) * appearance.shimmerRate, ringMagnification: appearance.ringMagnification,
                ghostVariation: min(max(0, appearance.ghostVariation), 1), fringe: appearance.fringe)
            return EffectDraw(LightFunction.lensFlare, record, payload: Data(elements: coatings.colors), colors: [context.resolveRGBA(primaryTint ?? .white), context.resolveRGBA(ghostTint ?? .white)])
        }
    }

    @MemberwiseInit(.public) public struct GodRays: DrawnEffect {
        public var lightOrigin: UnitPoint = .center
        public var density: CGFloat = 1
        public var decay: CGFloat = 1
        public var weight: CGFloat = 0.55
        public var tint: Color? = .white
        public var thresholdStops: CGFloat = CGFloat(log2(0.6))
        public var falloff: CGFloat = 2
        public var from: Coverage = .whole

        public var drivers: EffectDriver { from.drivers }
        public var authoredColors: Set<Color> { .stated(tint) }

        private func record(in context: EffectContext, budget: EffectBudget) -> GodRaysRecord {
            GodRaysRecord(
                source: LightingEffect.emission(Float(exp2(thresholdStops)), knee: 0.1, coverage: from, context: context), origin: SIMD2(Float(lightOrigin.x), Float(lightOrigin.y)),
                density: Float(min(max(density, 0), 1.5)), decay: Float(min(max(decay, 0.001), 1)), weight: Float(max(weight, 0)), falloff: Float(max(falloff, 0)),
                steps: UInt32(2 * (budget.maxBlurTaps + 4)))
        }

        public func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw {
            let record = record(in: context, budget: budget)
            let span = CGFloat(record.density)
            let reach = CGSize(
                width: size.width * max(abs(lightOrigin.x), abs(1 - lightOrigin.x)) * span, height: size.height * max(abs(lightOrigin.y), abs(1 - lightOrigin.y)) * span)
            return EffectDraw(LightFunction.godRays, record, colors: [context.resolveColor(tint, fallback: \.primaryInk)], images: [from.picture(in: size)?.image], reach: reach)
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try RenderingError.require(!from.readsPicture || image != nil, .requiredInput)
            try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
            let record = record(in: context, budget: budget)
            let color = EffectContext.convertLinearDisplayP3(context.resolveColor(tint, fallback: \.primaryInk), to: .extendedLinearSRGB)
            switch (record.weight, color.w) {
            case (...0, _), (_, ...0): try EffectDraw.unchanged.encode(source: source, destination: destination, context: context, into: &graph)
            default:
                let selected = try LightingEffect.extracted(source, mask: image, selection: record.source, context: context, session: session, into: &graph)
                let encodings = (context.destination.stored(in: source.pixelFormat).displayEncoding, context.destination.stored(in: destination.pixelFormat).displayEncoding)
                let pass = EffectLibrary.pass("lighting_shafts", textures: [destination, source, selected], buffers: [.value(record), .value(encodings.0), .value(encodings.1), .value(color)])
                try EffectLibrary.encode([pass], into: &graph, label: "Effects.LightRays")
            }
        }
    }

    @MemberwiseInit(.public) public struct RimLight: DrawnEffect {
        public var width: CGFloat = 4
        public var angle: Angle = .degrees(-45)
        public var intensity: CGFloat = 0.85
        public var color: Color? = nil

        public var authoredColors: Set<Color> { .stated(color) }

        private var facing: SIMD2<Float> { SIMD2(Float(cos(angle.radians)), Float(sin(angle.radians))) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = RimLightRecord(facing: facing, width: Float(min(max(width, 1), 16)), intensity: Float(max(0, intensity)))
            return EffectDraw(LightFunction.rimLight, record, colors: [context.resolveColor(color, fallback: \.primaryInk)], reach: .square(record.width))
        }

        public func encode(
            source: any MTLTexture, image: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            let bevel = LayerStyles.Bevel(depth: width, highlight: color, shade: .clear, opacity: intensity)
            try LayerStyles(bevel: bevel, lighting: .init(lights: [.init(direction: SIMD3(facing, 0), intensity: 1)])).encode(
                source: source, image: image, destination: destination, context: context, budget: budget, session: session, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct BacklitIconTile: DrawnEffect {
        public var cornerRadius: CGFloat = 14
        public var glowFalloff: CGFloat = 10
        public var glowStrength: CGFloat = 0.5
        public var glowColor: Color? = nil
        public var tileColor: Color? = nil
        public var fill: CGFloat = 0.92
        public var rounding: CGFloat = 0.42
        public var lighting: MaterialLighting = .init()

        public var authoredColors: Set<Color> { .stated(glowColor, tileColor) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = BacklitTileRecord(
                facing: LayerStyles.facing(lighting), radius: Float(max(0, cornerRadius)), falloff: Float(max(context.pixelLength, glowFalloff)), strength: Float(max(0, glowStrength)),
                fill: Float(min(max(fill, 0), 1)), rounding: Float(min(max(rounding, 0), 1)))
            return EffectDraw(LightFunction.backlitTile, record, colors: [context.resolveColor(glowColor, fallback: \.accent), context.resolveColor(tileColor, fallback: \.canvas)])
        }
    }

    @MemberwiseInit(.public) public struct AmbientWash: DrawnEffect {
        public var primaryColor: Color? = nil
        public var secondaryColor: Color? = nil
        public var speed: CGFloat = 0.5
        public var intensity: CGFloat = 0.25
        public var first: UnitPoint = .topLeading
        public var second: UnitPoint = .bottomTrailing
        public var drift: CGFloat = 0.18
        public var falloff: CGFloat = 2

        public var drivers: EffectDriver { speed * drift != 0 ? .clock : [] }
        public var authoredColors: Set<Color> { .stated(primaryColor, secondaryColor) }

        public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let phase = context.time * Double(speed)
            let offset = SIMD2(Float(sin(phase)), Float(cos(phase * 0.7))) * Float(drift)
            let record = AmbientWashRecord(
                first: SIMD2(Float(first.x), Float(first.y)) + offset, second: SIMD2(Float(second.x), Float(second.y)) - offset, falloff: Float(max(0, falloff)),
                opacity: Float(min(max(intensity, 0), 1)))
            return EffectDraw(LightFunction.ambientWash, record, colors: [context.resolveColor(primaryColor, fallback: \.accent), context.resolveColor(secondaryColor, fallback: \.surface)])
        }
    }

    @MemberwiseInit(.public) public struct RadianceCascades: DrawnEffect {
        public var reach: CGFloat = 32
        public var intensity: CGFloat = 0.65
        public var emissionThreshold: CGFloat = 0.55
        public var falloff: CGFloat = 0.08
        public var probeSpacing: Int = 4
        public var levels: Int = 2

        public func draw(in _: CGSize, context _: EffectContext, budget: EffectBudget) -> EffectDraw {
            let extent = max(Float(reach), 0)
            let rays = 1 << (2 * min(max(1, levels), 6))
            let steps = min(Float(max(1, budget.maxBlurTaps)), max(1, (extent / Float(max(1, probeSpacing))).rounded(.up)))
            let record = RadianceRecord(
                reach: extent, intensity: Float(max(0, intensity)), threshold: Float(max(emissionThreshold, 0)), falloff: Float(max(0, falloff)), rays: UInt32(min(rays, budget.maxBlurTaps + 4)),
                steps: UInt32(steps))
            return EffectDraw(LightFunction.radiance, record, reach: .square(record.reach))
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try LightingEffect.illuminate(
                source: source, destination: destination, reach: reach, gain: intensity, threshold: emissionThreshold, occlusion: 0, falloff: falloff, spacing: probeSpacing, levels: levels,
                context: context, budget: budget, session: session, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct IndirectLighting: DrawnEffect {
        public var radius: CGFloat = 14
        public var aoStrength: CGFloat = 0.45
        public var bounceStrength: CGFloat = 0.35
        public var falloff: CGFloat = 0.08
        public var probeSpacing: Int = 4
        public var levels: Int = 2

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw {
            let record = IndirectLightRecord(
                radius: max(Float(radius), 0), occlusion: Float(min(max(aoStrength, 0), 1)), bounce: Float(max(0, bounceStrength)), falloff: Float(max(0, falloff)))
            return EffectDraw(LightFunction.indirectLight, record, reach: .square(record.radius))
        }

        public func encode(
            source: any MTLTexture, image _: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
        ) throws(RenderingError) {
            try LightingEffect.illuminate(
                source: source, destination: destination, reach: radius, gain: bounceStrength, threshold: 0, occlusion: aoStrength, falloff: falloff, spacing: probeSpacing, levels: levels,
                context: context, budget: budget, session: session, into: &graph)
        }
    }

    // --- [ENCODING]

    fileprivate static func emission(_ threshold: Float, knee: Float, coverage: Coverage, context: EffectContext, opacity: Float = 0) -> LightSourceRecord {
        LightSourceRecord(coverage: coverage.record(at: context.time), threshold: max(threshold, 0), knee: min(max(knee, 0), max(threshold, 0)), opacity: opacity)
    }

    fileprivate static func spread(
        source: any MTLTexture, mask: (any MTLTexture)?, selection: LightSourceRecord, destination: any MTLTexture, intensity: Float, core: Float, occlusion: Float, tint: SIMD4<Float>,
        context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph,
        filtering: (any MTLTexture, any MTLTexture, inout PassGraph) throws(RenderingError) -> (first: any MTLTexture, green: (any MTLTexture)?, blue: (any MTLTexture)?)
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source], device: graph.commandQueue.device)
        let selected = try extracted(source, mask: mask, selection: selection, context: context, session: session, into: &graph)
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

    fileprivate static func extracted(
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

    fileprivate static func illuminate(
        source: any MTLTexture, destination: any MTLTexture, reach: CGFloat, gain: CGFloat, threshold: CGFloat, occlusion: CGFloat, falloff: CGFloat, spacing: Int, levels: Int, context: EffectContext,
        budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let count = min(max(1, levels), 6)
        let range = Float(max(reach, context.pixelLength) / context.pixelLength)
        let interval = max(range, 1) * 3 / Float((1 << (count * 2)) - 1)
        let selection = emission(Float(max(threshold, 0)), knee: 0.25, coverage: .whole, context: context, opacity: 1)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize { fileprivate var shortSide: Float { Float(max(1, min(width, height))) } }

extension SurfaceEffect where Self == LightingEffect.Bloom { public static var bloom: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.Halation { public static var halation: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.LensFlare { public static var lensFlare: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.GodRays { public static var godRays: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.RimLight { public static var rimLight: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.LayerStyles { public static var glowing: Self { Self(outerGlow: .init(radius: 6, opacity: 0.65), innerGlow: .init(radius: 6, opacity: 0.25)) } }
extension SurfaceEffect where Self == LightingEffect.BacklitIconTile { public static var backlitIconTile: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.AmbientWash { public static var ambientWash: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.RadianceCascades { public static var radianceCascades: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.IndirectLighting { public static var indirectLighting: Self { Self() } }
