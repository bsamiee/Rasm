internal import Algorithms
public import Color
public import CoreGraphics
public import EffectsLayout
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum LightFunction: String, EffectFunction {
    case spread = "light_spread"
    case lensFlare = "lens_flare"
    case godRays = "god_rays"
    case rimLight = "rim_light"
    case layerStyles = "layer_styles"
    case backlitTile = "backlit_tile"
    case gathered = "indirect_light"

    var usage: Shader.UsageType {
        switch self {
        case .lensFlare, .backlitTile: .colorEffect
        case .spread, .godRays, .rimLight, .layerStyles, .gathered: .layerEffect
        }
    }

    var dithersColor: Bool { usage == .colorEffect }
}

public enum LightingEffect: Sendable {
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
                let last = spectrum.stops.count <= 1 ? 0 : min(max(2, sampleCount), 4097) - 1
                samples = (0...last).map { index in (spectrum.color(at: Double(index) / Double(max(last, 1))) ?? .clear).linearRGBA(.sRGB, premultiplied: true) }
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

        fileprivate func sampled(tint: SIMD4<Float>, ghosts tinted: SIMD4<Float>) -> (ramps: [imaging_flare_ramp], colors: [SIMD4<Float>]) {
            let stages = [hotspot, starburst, bar, ring, ghosts]
            let starts = stages.map(\.samples.count).reductions(0, +)
            let ramps = zip(starts, stages).map { first, stage in imaging_flare_ramp(first: UInt32(first), count: UInt32(stage.samples.count), offset: 0) }
            return (ramps, stages.dropLast().flatMap { stage in stage.samples.map { color in color * tint } } + ghosts.samples.map { color in color * tinted })
        }
    }

    @MemberwiseInit(.public) public struct LayerStyles: RenderedEffect {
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
            public var position: shader_stroke_position = .center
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

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = record(taps: frame.reads(passes: [shadow?.blur, inset?.blur, outerGlow, innerGlow].count { glow in glow != nil }))
            let radius = max(record.outer_glow_radius, record.inner_glow_radius, record.stroke_width, record.bevel_depth)
            let shadow = pointwiseMax(record.drop_shadow_offset, -record.drop_shadow_offset) + record.drop_shadow_radius
            let inset = pointwiseMax(record.inner_shadow_offset, -record.inner_shadow_offset) + record.inner_shadow_radius
            let reach = pointwiseMax(SIMD2(repeating: radius), pointwiseMax(shadow, inset))
            return EffectDraw(LightFunction.layerStyles, record, colors: colors(in: frame.context), reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)))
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

        private func record(scale: Double = 1, taps: Int = 0) -> shader_layer_styles {
            let flags: shader_layer_effect_flags = [
                shadow == nil ? [] : .drop_shadow, inset == nil || insetMode == .satin ? [] : .inner_shadow, inset == nil || insetMode == .shadow ? [] : .satin, outerGlow == nil ? [] : .outer_glow,
                innerGlow == nil ? [] : .inner_glow, stroke == nil ? [] : .stroke, bevel == nil ? [] : .bevel
            ]
            let radius: (CGFloat?) -> Float = { value in Float(max(0, value ?? 0) * scale) }
            let vector: (CGSize?) -> SIMD2<Float> = { value in SIMD2(Float((value?.width ?? 0) * scale), Float((value?.height ?? 0) * scale)) }
            func profile(_ value: Float?) -> Float { value.map { $0.isFinite ? min(max($0, Float.ulpOfOne), 16) : 1 } ?? 1 }
            return shader_layer_styles(
                drop_shadow_offset: vector(shadow?.offset), inner_shadow_offset: vector(inset?.offset), facing: Self.facing(lighting), drop_shadow_radius: radius(shadow?.blur.radius),
                inner_shadow_radius: radius(inset?.blur.radius), outer_glow_radius: radius(outerGlow?.radius), inner_glow_radius: radius(innerGlow?.radius), stroke_width: radius(stroke?.width),
                bevel_depth: radius(bevel?.depth), stroke_position: stroke?.position ?? .center, flags: flags, drop_shadow_falloff: profile(shadow?.blur.falloff),
                inner_shadow_falloff: profile(inset?.blur.falloff), outer_glow_falloff: profile(outerGlow?.falloff), inner_glow_falloff: profile(innerGlow?.falloff),
                bevel_falloff: profile(bevel?.falloff), taps: Float(taps))
        }

        fileprivate static func facing(_ lighting: MaterialLighting) -> SIMD2<Float> {
            let heading = lighting.lights.first.map { SIMD2($0.direction.x, $0.direction.y) } ?? .zero
            let length = hypot(heading.x, heading.y)
            return length > 0 ? heading / length : .zero
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source])
            let (width, height) = (source.width, source.height)
            let field = try textures.session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: width, height: height, pixelFormat: .rgba32Float, label: "Effects.LayerStyles.Field")
            }
            let measured = try imaging_distance_transform.edge(of: shader_texture_channel.alpha.rawValue, above: 0.5).passes(from: source, field: field)
            let palette = colors(in: frame.context).map { color in EffectContext.convertLinearDisplayP3(color, to: .extendedLinearSRGB) }
            let encodings = [source, textures.destination].map { picture in Pass.Argument.value(frame.context.destination.stored(in: picture.pixelFormat).displayEncoding) }
            try EffectLibrary.encode(
                measured + [
                    EffectLibrary.pass(
                        "image_layer_styles", textures: [textures.destination, source, field], buffers: [.value(record(scale: 1 / Double(frame.context.pixelLength))), .array(palette)] + encodings)
                ], into: &graph, label: "Effects.LayerStyles")
        }
    }

    // --- [EFFECTS]

    @MemberwiseInit(.public) public struct Bloom: RenderedEffect {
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

        private func emission(in context: EffectContext) -> shader_light_source {
            LightingEffect.emission(thresholdStops.map { stops in Float(exp2(stops)) } ?? 0, knee: Float(knee), coverage: from, context: context)
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = shader_light_spread(
                source: emission(in: frame.context), join: LightingEffect.join(frame.context, intensity: Float(max(0, intensity)), core: Float(max(core, 0))), shares: .init(x: 1, y: 1, z: 1),
                radius: max(Float(radius) * frame.bounds.size.shortSide, 0), taps: Float(frame.reads()), falloff: Float(min(max(0, falloff), 8)), sigma: 1.0 / 3)
            return EffectDraw(
                LightFunction.spread, record, colors: [frame.context.resolveColor(tint, fallback: \.primaryInk)], images: [from.picture(in: frame.bounds.size)?.image], reach: .square(record.radius))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let support = Double(radius) * Double(min(source.width, source.height))
            let extent = Double(max(source.width, source.height))
            let octaves = support.isFinite ? max(0, log2(min(max(1, support), extent)) - 1) : 0
            let levels = Int(ceil(octaves))
            let outermostWeight = levels == 1 ? 1 : Float(1 + octaves - Double(levels))
            let color = EffectContext.convertLinearDisplayP3(frame.context.resolveColor(tint, fallback: \.primaryInk), to: .extendedLinearSRGB)
            try RenderingError.require(!from.readsPicture || textures.picture != nil, .requiredInput)
            switch (levels, intensity, color.w) {
            case (...0, _, _), (_, ...0, _), (_, _, ...0): try EffectDraw.unchanged.encode(source: source, destination: textures.destination, context: frame.context, into: &graph)
            default:
                try LightingEffect.spread(
                    source: source, mask: textures.picture, selection: emission(in: frame.context), destination: textures.destination, intensity: Float(Double(intensity) * min(1, octaves)), core: 1,
                    occlusion: 0, tint: SIMD4(1, 1, 1, color.w), context: frame.context, session: textures.session, into: &graph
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

    @MemberwiseInit(.public) public struct Halation: RenderedEffect {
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

        private func emission(in context: EffectContext) -> shader_light_source { LightingEffect.emission(threshold, knee: knee, coverage: from, context: context) }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let shares = shares
            let record = shader_light_spread(
                source: emission(in: frame.context), join: LightingEffect.join(frame.context, intensity: Float(max(0, strength))), shares: .init(shares),
                radius: max(Float(radius) * frame.bounds.size.shortSide, 0), taps: Float(frame.reads()), falloff: 0, sigma: 1.0 / 3)
            return EffectDraw(
                LightFunction.spread, record, colors: [frame.context.resolveRGBA(tint)], images: [from.picture(in: frame.bounds.size)?.image], reach: .square(record.radius * shares.max()))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let shares = shares
            try RenderingError.require(!from.readsPicture || textures.picture != nil, .requiredInput)
            try radius > 0 && strength > 0 && shares.max() > 0
                ? LightingEffect.spread(
                    source: source, mask: textures.picture, selection: emission(in: frame.context), destination: textures.destination, intensity: Float(strength), core: 0, occlusion: 0,
                    tint: frame.context.resolveLinearSRGB(tint) * SIMD4(shares, 1), context: frame.context, session: textures.session, into: &graph
                ) { input, output, graph throws(RenderingError) in
                    let unique = Set([shares.x, shares.y, shares.z].filter { $0 > 0 }).sorted()
                    let additional = try textures.session.resources(of: Self.self, for: (output.width, output.height, output.pixelFormat, unique.count), in: graph) {
                        allocator throws(RenderingError) in
                        try unique.dropFirst().map { _ throws(RenderingError) in
                            try allocator.texture(width: output.width, height: output.height, pixelFormat: output.pixelFormat, label: "Halation.Layer")
                        }
                    }
                    let widest = radius * CGFloat(min(source.width, source.height)) * frame.context.pixelLength
                    let layers = try zip(unique, [output] + additional).enumerated().map { layer, entry throws(RenderingError) in
                        let (share, target) = entry
                        try blur(input, into: target, radius: widest * CGFloat(share), layer: layer, in: frame, session: textures.session, graph: &graph)
                        return (share, target)
                    }
                    let plane = Dictionary(uniqueKeysWithValues: layers)
                    return (plane[shares.x] ?? input, plane[shares.y] ?? input, plane[shares.z] ?? input)
                } : EffectDraw.unchanged.encode(source: source, destination: textures.destination, context: frame.context, into: &graph)
        }

        private func blur(
            _ input: any MTLTexture, into target: any MTLTexture, radius: CGFloat, layer: Int, in frame: EffectFrame, session: ComputeEffectSession, graph: inout PassGraph
        ) throws(RenderingError) {
            let sigma = Double(radius) / (3 * Double(frame.context.pixelLength))
            let window = ceil(4 * sigma)
            switch window {
            case 0: try graph.encode(.copy(from: input, to: target))
            case 1... where 2 * window <= Double(frame.reads(passes: 2)):
                let weights = ImageConvolution.gaussianWeights(sigma: sigma, reach: Int(window))
                let across = try ImageConvolution(size: SIMD2(Int32(weights.count), 1), weights: weights)
                let down = try across.transposed
                let intermediate = try session.resources(of: ImageConvolution.self, for: (input.width, input.height, input.pixelFormat), in: graph) { allocator throws(RenderingError) in
                    try allocator.texture(width: input.width, height: input.height, pixelFormat: input.pixelFormat, label: "Halation.Horizontal")
                }
                try graph.encode(across.passes(from: input, into: intermediate) + down.passes(from: intermediate, into: target))
            default:
                try BlurEffect.Gaussian(radius: radius, sigma: radius / 3, edge: .clamp).encode(
                    EffectTextures(source: input, destination: target, session: session.instance(layer)),
                    in: EffectFrame(covering: target, context: frame.context.withTime(frame.context.time, destination: .extendedLinearSRGB), budget: frame.budget), into: &graph)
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

        public var drivers: EffectDriver { (appearance.followsPointer ? EffectDriver.hover : []).union(appearance.shimmerRate != 0 && appearance.starburst.gain > 0 ? .clock : []) }
        public var authoredColors: Set<Color> { .stated(primaryTint, ghostTint) }

        private func elements(_ ramps: [imaging_flare_ramp], at time: Double) -> [imaging_flare_element] {
            func placed(_ index: Int, _ stage: FlareAppearance.Stage, _ shape: imaging_flare_shape, size: CGFloat, from first: Float = 1, to last: Float? = nil) -> imaging_flare_element {
                var element = imaging_flare_element(shape, light: SIMD3(repeating: max(0, stage.gain)), size: Float(max(0, size)), from: first, to: last)
                element.colors = ramps[index]
                element.seed = metal_seed_parameters(seed: Int32(bitPattern: seed), draw: UInt32(index), stream: Self.self)
                return element
            }
            var glow = placed(0, appearance.hotspot, .glow, size: hotspotRadius)
            glow.softness = max(0, appearance.hotspotSoftness) * glow.size
            var star = placed(1, appearance.starburst, .star, size: CGFloat(appearance.starburstLength))
            (star.falloff, star.rays, star.sharpness) = (2, max(0, appearance.starburstDensity), max(0, appearance.starburstSharpness))
            star.shimmer = Float(time) * appearance.shimmerRate
            var streak = placed(2, appearance.bar, .streak, size: streakScale)
            (streak.width, streak.falloff, streak.turn) = (Float(max(0, barWidth)), Float(max(0, barFalloff)), Float((appearance.barDirection - .degrees(90)).radians))
            var ring = placed(3, appearance.ring, .ring, size: ringRadius, from: appearance.ringMagnification)
            (ring.width, ring.softness) = (Float(max(0, ringWidth)), 0.25 * Float(max(0, ringWidth)))
            var opening = placed(4, appearance.ghosts, .opening, size: ghostRadius, from: appearance.ghostSpan.x, to: appearance.ghostSpan.y)
            (opening.copies, opening.spacing) = (UInt32(min(max(0, ghosts), Int(imaging_flare_copy_limit))), Float(max(0.01, ghostSpacing)))
            (opening.variation, opening.softness) = (min(max(0, appearance.ghostVariation), 1), Float(max(0, ghostSoftness)) * opening.size)
            return [glow, star, streak, ring, opening].filter { element in element.light.x > 0 && element.size > 0 && element.copies > 0 }
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let origin = appearance.followsPointer ? frame.context.interaction.location(resting: lightOrigin) : lightOrigin
            let coatings = appearance.sampled(tint: frame.context.resolveLinearSRGB(primaryTint ?? .white), ghosts: frame.context.resolveLinearSRGB(ghostTint ?? .white))
            return EffectDraw(
                lamp: imaging_lamp(at: origin, in: frame.bounds.size, light: SIMD3(repeating: Float(max(0, intensity))), radius: Float(max(0, hotspotRadius))),
                through: Lens_pupil(iris: iris.record, axial_color: appearance.fringe, spherical: 0, coma: 0, astigmatism: 0, barrel: 0, swirl: 0),
                elements: elements(coatings.ramps, at: frame.context.time), colors: coatings.colors)
        }
    }

    @MemberwiseInit(.public) public struct GodRays: DrawnEffect {
        public var lightOrigin: UnitPoint = .center
        public var density: CGFloat = 1
        public var decay: CGFloat = 1
        public var weight: CGFloat = 0.55
        public var lampRadius: CGFloat = 0
        public var shade: CGFloat = 0
        public var tint: Color? = .white
        public var thresholdStops: CGFloat = CGFloat(log2(0.6))
        public var falloff: CGFloat = 2
        public var reach: CGFloat = 1
        public var jitter: CGFloat = 0
        public var seed: UInt32 = 0
        public var from: Coverage = .whole

        public var drivers: EffectDriver { from.drivers }
        public var authoredColors: Set<Color> { .stated(tint) }

        private func shafts(over extent: SIMD2<Float>, in frame: EffectFrame) -> imaging_shafts {
            let lamp = imaging_lamp(
                at: lightOrigin, in: CGSize(width: CGFloat(extent.x), height: CGFloat(extent.y)), light: SIMD3(repeating: Float(max(weight, 0))), radius: Float(max(lampRadius, 0)))
            return imaging_shafts(
                lamp: lamp, reach: simd_length(extent) / max(extent.min(), 1) * Float(min(max(reach, 0), 1)), density: Float(min(max(density, 0), 1.5)),
                falloff: Float(max(falloff, 0)) - Float(log2(min(max(decay, 0.001), 1))), jitter: Float(min(max(jitter, 0), 1)),
                samples: UInt32(min(frame.reads(), Int(imaging_shafts_sample_limit))), shade: Float(min(max(shade, 0), 1)), seed: metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: Self.self))
        }

        private func emission(in context: EffectContext) -> shader_light_source { LightingEffect.emission(Float(exp2(thresholdStops)), knee: 0.1, coverage: from, context: context) }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = EffectsLayout.shader_god_rays(source: emission(in: frame.context), shafts: shafts(over: SIMD2(Float(frame.bounds.size.width), Float(frame.bounds.size.height)), in: frame))
            let span = CGFloat(record.shafts.density)
            let reach = CGSize(
                width: frame.bounds.size.width * max(abs(lightOrigin.x), abs(1 - lightOrigin.x)) * span, height: frame.bounds.size.height * max(abs(lightOrigin.y), abs(1 - lightOrigin.y)) * span)
            return EffectDraw(LightFunction.godRays, record, colors: [frame.context.resolveColor(tint, fallback: \.primaryInk)], images: [from.picture(in: frame.bounds.size)?.image], reach: reach)
        }

    }

    @MemberwiseInit(.public) public struct RimLight: DrawnEffect {
        public var width: CGFloat = 4
        public var angle: Angle = .degrees(-45)
        public var intensity: CGFloat = 0.85
        public var color: Color? = nil

        public var authoredColors: Set<Color> { .stated(color) }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = EffectsLayout.shader_rim_light(facing: angle.direction, width: Float(min(max(width, frame.context.pixelLength), 16)), intensity: Float(max(0, intensity)))
            return EffectDraw(LightFunction.rimLight, record, colors: [frame.context.resolveColor(color, fallback: \.primaryInk)], reach: .square(record.width))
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

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = shader_backlit_tile(
                facing: LayerStyles.facing(lighting), radius: Float(max(0, cornerRadius)), falloff: Float(max(frame.context.pixelLength, glowFalloff)), strength: Float(max(0, glowStrength)),
                fill: Float(min(max(fill, 0), 1)), rounding: Float(min(max(rounding, 0), 1)))
            return EffectDraw(LightFunction.backlitTile, record, colors: [frame.context.resolveColor(glowColor, fallback: \.accent), frame.context.resolveColor(tileColor, fallback: \.canvas)])
        }
    }

    @MemberwiseInit(.public) public struct AmbientWash: RenderedEffect {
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

        private func field(in context: EffectContext) -> PointGradient {
            let phase = context.time * Double(speed)
            let offset = SIMD2(Float(sin(phase)), Float(cos(phase * 0.7))) * Float(drift)
            let color = { (stated: Color?, fallback: KeyPath<ThemeUniforms, SIMD4<Float>>) in EffectContext.color(inLinearDisplayP3: context.resolveColor(stated, fallback: fallback)) }
            return PointGradient(
                points: [
                    .init(position: SIMD2(Float(first.x), Float(first.y)) + offset, color: color(primaryColor, \.accent)),
                    .init(position: SIMD2(Float(second.x), Float(second.y)) - offset, color: color(secondaryColor, \.surface))
                ], falloff: Float(max(0, falloff)), grain: 0)
        }

        private var limit: EffectLimit { EffectLimit(mix: Double(min(max(intensity, 0), 1)), space: .sceneLinear()) }

        public func draw(in frame: EffectFrame) -> EffectDraw { field(in: frame.context).draw(in: frame).limited(by: limit, at: frame.context.time, in: frame.bounds.size) }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            try Limited(base: field(in: frame.context), limit: limit).encode(textures, in: frame, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct RadianceCascades: RenderedEffect {
        public var reach: CGFloat = 32
        public var intensity: CGFloat = 0.65
        public var emissionThreshold: CGFloat = 0.55
        public var knee: CGFloat = 0.25
        public var falloff: CGFloat = 0.08
        public var probeSpacing: Int = 4
        public var levels: Int = 2

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let extent = max(Float(reach), 0)
            let reads = frame.reads()
            let rays = min(1 << (2 * min(max(1, levels), 6)), reads / 4, Int(effect_indirect_light_ray_limit))
            let steps = min(Float(reads / rays), max(1, (extent / Float(max(1, probeSpacing))).rounded(.up)))
            let gain = Float(max(0, intensity))
            var record = effect_indirect_light_glow
            record.threshold = Float(max(emissionThreshold, 0))
            record.knee = Float(max(0, knee))
            record.reach = extent
            record.falloff = Float(max(0, falloff))
            record.tint = packed_float3(x: gain, y: gain, z: gain)
            record.rays = UInt32(rays)
            record.steps = UInt32(min(steps, Float(effect_indirect_light_step_limit)))
            return EffectDraw(LightFunction.gathered, record, reach: .square(extent))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try LightingEffect.illuminate(
                source: source, destination: textures.destination, reach: reach, gain: intensity, threshold: emissionThreshold, knee: knee, occlusion: 0, falloff: falloff, spacing: probeSpacing,
                levels: levels, context: frame.context, budget: frame.budget, session: textures.session, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct IndirectLighting: RenderedEffect {
        public var radius: CGFloat = 14
        public var aoStrength: CGFloat = 0.45
        public var bounceStrength: CGFloat = 0.35
        public var falloff: CGFloat = 0.08
        public var probeSpacing: Int = 4
        public var levels: Int = 2

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let extent = max(Float(radius), 0)
            let gain = Float(max(0, bounceStrength))
            var record = effect_indirect_light_bounce
            record.reach = extent
            record.falloff = Float(max(0, falloff))
            record.tint = packed_float3(x: gain, y: gain, z: gain)
            record.occlusion = Float(min(max(aoStrength, 0), 1))
            record.rays = min(record.rays, UInt32(frame.reads() / 4))
            return EffectDraw(LightFunction.gathered, record, reach: .square(extent))
        }

        public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try LightingEffect.illuminate(
                source: source, destination: textures.destination, reach: radius, gain: bounceStrength, threshold: 0, knee: 0, occlusion: aoStrength, falloff: falloff, spacing: probeSpacing,
                levels: levels, context: frame.context, budget: frame.budget, session: textures.session, into: &graph)
        }
    }

    // --- [ENCODING]

    fileprivate static func emission(_ threshold: Float, knee: Float, coverage: Coverage, context: EffectContext) -> shader_light_source {
        shader_light_source(coverage: coverage.record(at: context.time), bright: Bright_pass_parameters(threshold: max(threshold, 0), knee: min(max(knee, 0), max(threshold, 0))))
    }

    fileprivate static func join(_ context: EffectContext, source: (any MTLTexture)? = nil, destination: (any MTLTexture)? = nil, intensity: Float, core: Float = 0, occlusion: Float = 0) -> Glare_join
    {
        let encoding = { (texture: (any MTLTexture)?) in texture.map { context.destination.stored(in: $0.pixelFormat).displayEncoding } ?? context.destination.displayEncoding }
        return Glare_join(source: encoding(source), destination: encoding(destination), intensity: intensity, core: core, occlusion: occlusion)
    }

    fileprivate static func spread(
        source: any MTLTexture, mask: (any MTLTexture)?, selection: shader_light_source, destination: any MTLTexture, intensity: Float, core: Float, occlusion: Float, tint: SIMD4<Float>,
        opacity: Float = 0, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph,
        filtering: (any MTLTexture, any MTLTexture, inout PassGraph) throws(RenderingError) -> (first: any MTLTexture, green: (any MTLTexture)?, blue: (any MTLTexture)?)
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source])
        let format = spreadFormat(source, destination)
        let selected = try extracted(source, mask: mask, selection: selection, opacity: opacity, format: format, context: context, session: session, into: &graph)
        let glow = try session.resources(of: Glare_join.self, for: (source.width, source.height, format), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: source.width, height: source.height, pixelFormat: format, label: "Light.Spread")
        }
        let layers = try filtering(selected, glow, &graph)
        let settings = join(context, source: source, destination: destination, intensity: intensity, core: core, occlusion: occlusion)
        try EffectLibrary.encode(
            ImageOptics.glareJoin(source, spread: layers.first, into: destination, settings: settings, tint: tint, source: selected, green: layers.green, blue: layers.blue), into: &graph)
    }

    fileprivate static func spreadFormat(_ source: any MTLTexture, _ destination: any MTLTexture) -> MTLPixelFormat {
        source.device.supports32BitFloatFiltering && (source.pixelFormat == .rgba32Float || destination.pixelFormat == .rgba32Float) ? .rgba32Float : .rgba16Float
    }

    fileprivate static func extracted(
        _ source: any MTLTexture, mask: (any MTLTexture)?, selection: shader_light_source, opacity: Float = 0, format: MTLPixelFormat, context: EffectContext, session: ComputeEffectSession,
        into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let selected = try session.resources(of: shader_light_source.self, for: (source.width, source.height, format), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: source.width, height: source.height, pixelFormat: format, label: "Light.Source")
        }
        let shape = selection.coverage
        let coverage: (any MTLTexture)? =
            switch shape.kind {
            case .constant where (shape.inverted == 0 ? shape.shape.x >= 1 : shape.shape.x <= 0): nil
            default:
                try session.resources(of: Coverage.self, for: (source.width, source.height), in: graph) { allocator throws(RenderingError) in
                    try allocator.texture(width: source.width, height: source.height, pixelFormat: .r16Float, label: "Light.Coverage")
                }
            }
        let color = context.destination.stored(in: source.pixelFormat)
        try coverage.map { baked throws(RenderingError) in
            let picture = try shader_varying(coverage: shape, value: 1, least: 0).picture(mask, session: session, into: &graph)
            try EffectDraw(CoverageFunction.coverage, shape).encode(
                source: shape.kind == .light ? source : nil, destination: baked, context: context.withTime(context.time, destination: color), into: &graph, image: picture)
        }
        let settings = Glare_source(bright: selection.bright, opacity: opacity, encoding: color.displayEncoding)
        try EffectLibrary.encode(ImageOptics.glareSource(source, into: selected, settings: settings, coverage: coverage), into: &graph)
        return selected
    }

    fileprivate static func illuminate(
        source: any MTLTexture, destination: any MTLTexture, reach: CGFloat, gain: CGFloat, threshold: CGFloat, knee: CGFloat, occlusion: CGFloat, falloff: CGFloat, spacing: Int, levels: Int,
        context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) {
        let count = min(max(1, levels), 6)
        let range = Float(max(reach, context.pixelLength) / context.pixelLength)
        let interval = max(range, 1) * 3 / Float((1 << (count * 2)) - 1)
        let selection = emission(Float(threshold), knee: Float(knee), coverage: .whole, context: context)
        try spread(
            source: source, mask: nil, selection: selection, destination: destination, intensity: Float(max(gain, 0)), core: 0, occlusion: Float(min(max(occlusion, 0), 1)), tint: SIMD4(repeating: 1),
            opacity: 1, context: context, session: session, into: &graph
        ) { selected, output, graph throws(RenderingError) in
            try FieldImageEffect.radiance(baseInterval: interval, probeSpacing: max(1, spacing), maximumLevels: count, falloff: Float(max(falloff, 0) * context.pixelLength)).encode(
                EffectTextures(source: selected, destination: output, session: session), in: EffectFrame(covering: output, context: context, budget: budget), into: &graph)
            return (output, nil, nil)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGSize { fileprivate var shortSide: Float { Float(max(1, min(width, height))) } }

extension imaging_flare_element {
    internal init(_ shape: imaging_flare_shape, light: SIMD3<Float>, size: Float, from first: Float = 1, to last: Float? = nil) {
        self.init()
        (self.shape, self.copies, self.light, self.size) = (shape, 1, .init(light), size)
        (self.first, self.last, self.spacing) = (first, last ?? first, 1)
    }
}

extension imaging_lamp {
    internal init(at place: UnitPoint, in size: CGSize, light: SIMD3<Float>, radius: Float) {
        self.init()
        anchor.position = SIMD2(Float(place.x * size.width), Float(place.y * size.height))
        (self.light, self.radius) = (.init(light), radius)
    }
}

extension EffectDraw {
    internal init(lamp: imaging_lamp, through pupil: Lens_pupil, elements: [imaging_flare_element], colors: [SIMD4<Float>] = []) {
        var record = shader_lens_flare(flare: imaging_flare(), lamp: lamp, colors: UInt32(colors.count))
        record.flare.lens.pupil = pupil
        record.flare.dust = .field(octaves: 1)
        record.flare.elements = UInt32(elements.count)
        self.init(LightFunction.lensFlare, record, payload: Data(elements: colors) + Data(elements: elements))
    }
}

extension SurfaceEffect where Self == LightingEffect.Bloom { public static var bloom: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.Halation { public static var halation: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.LensFlare { public static var lensFlare: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.GodRays { public static var godRays: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.RimLight { public static var rimLight: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.LayerStyles {
    public static var glowing: Self { Self(outerGlow: .init(radius: 6, opacity: 0.65), innerGlow: .init(radius: 6, opacity: 0.25)) }

    public static func rimLight(width: CGFloat = 4, angle: Angle = .degrees(-45), intensity: CGFloat = 0.85, color: Color? = nil) -> Self {
        let light = MaterialLighting.Light(direction: SIMD3(Float(cos(angle.radians)), Float(sin(angle.radians)), 0), intensity: 1)
        return Self(bevel: .init(depth: width, highlight: color, shade: .clear, opacity: intensity), lighting: .init(lights: [light]))
    }
}
extension SurfaceEffect where Self == LightingEffect.BacklitIconTile { public static var backlitIconTile: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.AmbientWash { public static var ambientWash: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.RadianceCascades { public static var radianceCascades: Self { Self() } }
extension SurfaceEffect where Self == LightingEffect.IndirectLighting { public static var indirectLighting: Self { Self() } }
