internal import Algorithms
public import Color
public import CoreGraphics
public import EffectsLayout
internal import Imaging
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
    case gathered = "gathered_light"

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

        fileprivate func sampled(fitting width: Int = .max) -> (spectra: Flare_spectra, colors: [SIMD4<Float>]) {
            let stages = [hotspot, starburst, bar, ring, ghosts]
            let counts = stages.map { stage -> Int in stage.samples.count }
            let limit = width / stages.count
            let fits = counts.reduce(0, +) <= width
            let ramps = stages.map { stage -> [SIMD4<Float>] in
                switch (fits, stage.samples.count) {
                case (false, let count) where count > limit: Stage(spectrum: stage.spectrum, sampleCount: limit).samples
                default: stage.samples
                }
            }
            let sizes = ramps.map(\.count)
            let starts = sizes.reductions(0, +)
            let records = zip(starts, sizes).map { first, count in Flare_ramp(first: UInt32(first), count: UInt32(count), offset: 0) }
            return (Flare_spectra(hotspot: records[0], starburst: records[1], bar: records[2], ring: records[3], ghosts: records[4]), ramps.flatMap(\.self))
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
            let record = record(taps: frame.budget.maxBlurTaps)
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

        public func encode(_ textures: EffectTextures, image _: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source])
            let (width, height) = (source.width, source.height)
            try RenderingError.require(width < Int(Int16.max) && height < Int(Int16.max), .parameters)
            let (field, offsets, sites) = try textures.session.resources(of: Self.self, for: (width, height), in: graph) { allocator throws(RenderingError) in
                (
                    try allocator.texture(width: width, height: height, pixelFormat: .rgba32Float, label: "Effects.LayerStyles.Field"),
                    try allocator.buffer(of: SIMD2<UInt16>.self, count: width * height, label: "Effects.LayerStyles.Offsets"),
                    try allocator.buffer(of: SIMD2<UInt16>.self, count: 2 * width * height, label: "Effects.LayerStyles.Sites")
                )
            }
            let edges = shader_edt(width: UInt32(width), height: UInt32(height), alpha_threshold: 0.5, invert_mask: 0)
            let lines: (Int) -> Pass.Grid = { count in .threads(MTLSize(width: count, height: 2, depth: 1)) }
            let palette = colors(in: frame.context).map { color in EffectContext.convertLinearDisplayP3(color, to: .extendedLinearSRGB) }
            let encodings = [source, textures.destination].map { picture in Pass.Argument.value(frame.context.destination.stored(in: picture.pixelFormat).displayEncoding) }
            try EffectLibrary.encode(
                [
                    EffectLibrary.pass("edt_row_pass", textures: [source], buffers: [.value(edges), .buffer(offsets)], grid: lines(height)),
                    EffectLibrary.pass("edt_col_pass", textures: [field], buffers: [.value(edges), .buffer(offsets), .buffer(sites)], grid: lines(width)),
                    EffectLibrary.pass(
                        "image_layer_styles", textures: [textures.destination, source, field], buffers: [.value(record(scale: 1 / Double(frame.context.pixelLength))), .array(palette)] + encodings)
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

        private func emission(in context: EffectContext) -> shader_light_source {
            LightingEffect.emission(thresholdStops.map { stops in Float(exp2(stops)) } ?? 0, knee: Float(knee), coverage: from, context: context)
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = shader_light_spread(
                source: emission(in: frame.context), join: LightingEffect.join(frame.context, intensity: Float(max(0, intensity)), core: Float(max(core, 0))), shares: .init(x: 1, y: 1, z: 1),
                radius: max(Float(radius) * frame.bounds.size.shortSide, 0), taps: Float(frame.budget.maxBlurTaps + 4), falloff: Float(min(max(0, falloff), 8)), sigma: 1.0 / 3)
            return EffectDraw(
                LightFunction.spread, record, colors: [frame.context.resolveColor(tint, fallback: \.primaryInk)], images: [from.picture(in: frame.bounds.size)?.image], reach: .square(record.radius))
        }

        public func encode(_ textures: EffectTextures, image: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let support = Double(radius) * Double(min(source.width, source.height))
            let extent = Double(max(source.width, source.height))
            let octaves = support.isFinite ? max(0, log2(min(max(1, support), extent)) - 1) : 0
            let levels = Int(ceil(octaves))
            let outermostWeight = levels == 1 ? 1 : Float(1 + octaves - Double(levels))
            let color = EffectContext.convertLinearDisplayP3(frame.context.resolveColor(tint, fallback: \.primaryInk), to: .extendedLinearSRGB)
            try RenderingError.require(!from.readsPicture || image != nil, .requiredInput)
            switch (levels, intensity, color.w) {
            case (...0, _, _), (_, ...0, _), (_, _, ...0): try EffectDraw.unchanged.encode(source: source, destination: textures.destination, context: frame.context, into: &graph)
            default:
                try LightingEffect.spread(
                    source: source, mask: image, selection: emission(in: frame.context), destination: textures.destination, intensity: Float(Double(intensity) * min(1, octaves)), core: 1,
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

        private func emission(in context: EffectContext) -> shader_light_source { LightingEffect.emission(threshold, knee: knee, coverage: from, context: context) }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let shares = shares
            let record = shader_light_spread(
                source: emission(in: frame.context), join: LightingEffect.join(frame.context, intensity: Float(max(0, strength))), shares: .init(shares),
                radius: max(Float(radius) * frame.bounds.size.shortSide, 0), taps: Float(frame.budget.maxBlurTaps + 4), falloff: 0, sigma: 1.0 / 3)
            return EffectDraw(
                LightFunction.spread, record, colors: [frame.context.resolveRGBA(tint)], images: [from.picture(in: frame.bounds.size)?.image], reach: .square(record.radius * shares.max()))
        }

        public func encode(_ textures: EffectTextures, image: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            let shares = shares
            try RenderingError.require(!from.readsPicture || image != nil, .requiredInput)
            try radius > 0 && strength > 0 && shares.max() > 0
                ? LightingEffect.spread(
                    source: source, mask: image, selection: emission(in: frame.context), destination: textures.destination, intensity: Float(strength), core: 0, occlusion: 0,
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
                        try blur(input, into: target, radius: widest * CGFloat(share), layer: layer, context: frame.context, budget: frame.budget, session: textures.session, graph: &graph)
                        return (share, target)
                    }
                    let plane = Dictionary(uniqueKeysWithValues: layers)
                    return (plane[shares.x] ?? input, plane[shares.y] ?? input, plane[shares.z] ?? input)
                } : EffectDraw.unchanged.encode(source: source, destination: textures.destination, context: frame.context, into: &graph)
        }

        private func blur(
            _ input: any MTLTexture, into target: any MTLTexture, radius: CGFloat, layer: Int, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, graph: inout PassGraph
        ) throws(RenderingError) {
            let sigma = Double(radius) / (3 * Double(context.pixelLength))
            let window = ceil(4 * sigma)
            switch window {
            case 0: try graph.encode(.copy(from: input, to: target))
            case 1... where window <= Double(2 * budget.maxBlurTaps):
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
                    in: EffectFrame(covering: target, context: context.withTime(context.time, destination: .extendedLinearSRGB), budget: budget), into: &graph)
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

        private func record(pixels: SIMD2<Float>, spectra: Flare_spectra, context: EffectContext) -> Flare_layer {
            let origin = appearance.followsPointer ? context.interaction.location(resting: lightOrigin) : lightOrigin
            let side = max(1, pixels.min())
            var record = Flare_layer()
            record.lens.pupil = Lens_pupil(iris: iris.record, axial_color: appearance.fringe, spherical: 0, coma: 0, astigmatism: 0, barrel: 0, swirl: 0)
            record.anchor.position = SIMD2(Float(origin.x), Float(origin.y)) * pixels
            record.streaks = .field(octaves: 1)
            record.field = metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: Self.self)
            record.draws = metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: Flare_layer.self)
            record.frame = GeneratedLayer.centered(in: pixels).frame
            record.spectra = spectra
            let gain = { (stage: FlareAppearance.Stage) in max(0, stage.gain) * Float(max(0, intensity)) }
            (record.hotspot_gain, record.hotspot_size, record.hotspot_band) = (
                gain(appearance.hotspot), Float(max(0, hotspotRadius)), max(0, appearance.hotspotSoftness) * Float(max(0, hotspotRadius)) * side
            )
            (record.starburst_gain, record.starburst_length) = (gain(appearance.starburst), max(0, appearance.starburstLength))
            (record.starburst_density, record.starburst_sharpness) = (max(0, appearance.starburstDensity), max(0, appearance.starburstSharpness))
            record.shimmer = Float(context.time) * appearance.shimmerRate
            (record.bar_gain, record.bar_length, record.bar_thickness) = (gain(appearance.bar), Float(max(0, streakScale)), Float(max(0, barWidth)) * side)
            (record.bar_turn, record.bar_falloff) = (appearance.barDirection.direction, Float(max(0, barFalloff)))
            (record.ring_gain, record.ring_radius, record.ring_width) = (gain(appearance.ring), Float(max(0, ringRadius)), Float(max(0, ringWidth)))
            (record.ring_band, record.ring_magnification) = (max(1, 0.25 * Float(max(0, ringWidth)) * side), appearance.ringMagnification)
            (record.ghost_gain, record.ghost_size, record.ghost_softness) = (gain(appearance.ghosts), Float(max(0, ghostRadius)) * side, Float(max(0, ghostSoftness)))
            (record.ghost_first, record.ghost_last) = (appearance.ghostSpan.x, appearance.ghostSpan.y)
            (record.ghost_variation, record.ghost_count) = (min(max(0, appearance.ghostVariation), 1), Int32(min(max(0, ghosts), Int(flare_ghost_limit))))
            record.ghost_spacing = Float(max(0.01, ghostSpacing))
            return record
        }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let coatings = appearance.sampled()
            return EffectDraw(
                LightFunction.lensFlare, record(pixels: SIMD2(Float(frame.bounds.size.width), Float(frame.bounds.size.height)), spectra: coatings.spectra, context: frame.context),
                payload: Data(elements: coatings.colors), colors: [frame.context.resolveRGBA(primaryTint ?? .white), frame.context.resolveRGBA(ghostTint ?? .white)])
        }

        public func encode(_ textures: EffectTextures, image _: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try textures.destination.requireExtent(of: [source])
            let coatings = appearance.sampled(fitting: graph.commandQueue.device.maximumTexture2DExtent)
            let tints = (frame.context.resolveLinearSRGB(primaryTint ?? .white), frame.context.resolveLinearSRGB(ghostTint ?? .white))
            let tinted = coatings.colors.enumerated().map { index, color in SIMD4(color.x, color.y, color.z, 1) * (UInt32(index) >= coatings.spectra.ghosts.first ? tints.1 : tints.0) }
            let flare = record(pixels: SIMD2(Float(source.width), Float(source.height)), spectra: coatings.spectra, context: frame.context)
            let format = LightingEffect.spreadFormat(source, textures.destination)
            let layer = try textures.session.resources(of: Self.self, for: (source.width, source.height, format), in: graph) { allocator throws(RenderingError) in
                try allocator.texture(width: source.width, height: source.height, pixelFormat: format, label: "Light.Flare")
            }
            let table = try ImageColorTable(tinted, on: graph.commandQueue.device)
            let settings = LightingEffect.join(frame.context, source: source, destination: textures.destination, intensity: 1)
            try EffectLibrary.encode(
                flare.passes(spectrum: table, into: layer) + ImageOptics.glareJoin(source, spread: layer, into: textures.destination, settings: settings), into: &graph, label: "Effects.LensFlare")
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
        public var reach: CGFloat = 1
        public var jitter: CGFloat = 0
        public var seed: UInt32 = 0
        public var from: Coverage = .whole

        public var drivers: EffectDriver { from.drivers }
        public var authoredColors: Set<Color> { .stated(tint) }

        private func march(over extent: SIMD2<Float>, budget: EffectBudget) -> Ray_march {
            let position = SIMD2(Float(lightOrigin.x), Float(lightOrigin.y)) * extent
            return Ray_march(
                anchor: .init(camera: .init(), target: .zero, position: position, projected: 0), seed: metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: Self.self),
                reach: simd_length(extent) * Float(min(max(reach, 0), 1)), jitter: Float(min(max(jitter, 0), 1)), gain: Float(max(weight, 0)),
                falloff: Float(max(falloff, 0)) - Float(log2(min(max(decay, 0.001), 1))), samples: UInt32(min(2 * (budget.maxBlurTaps + 4), Int(ray_sample_limit))),
                density: Float(min(max(density, 0), 1.5)))
        }

        private func emission(in context: EffectContext) -> shader_light_source { LightingEffect.emission(Float(exp2(thresholdStops)), knee: 0.1, coverage: from, context: context) }

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = EffectsLayout.shader_god_rays(
                source: emission(in: frame.context), march: march(over: SIMD2(Float(frame.bounds.size.width), Float(frame.bounds.size.height)), budget: frame.budget))
            let span = CGFloat(record.march.density)
            let reach = CGSize(
                width: frame.bounds.size.width * max(abs(lightOrigin.x), abs(1 - lightOrigin.x)) * span, height: frame.bounds.size.height * max(abs(lightOrigin.y), abs(1 - lightOrigin.y)) * span)
            return EffectDraw(LightFunction.godRays, record, colors: [frame.context.resolveColor(tint, fallback: \.primaryInk)], images: [from.picture(in: frame.bounds.size)?.image], reach: reach)
        }

        public func encode(_ textures: EffectTextures, image: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try RenderingError.require(!from.readsPicture || image != nil, .requiredInput)
            try textures.destination.requireExtent(of: [source])
            let march = march(over: SIMD2(Float(source.width), Float(source.height)), budget: frame.budget)
            let color = EffectContext.convertLinearDisplayP3(frame.context.resolveColor(tint, fallback: \.primaryInk), to: .extendedLinearSRGB)
            switch (march.gain, color.w) {
            case (...0, _), (_, ...0): try EffectDraw.unchanged.encode(source: source, destination: textures.destination, context: frame.context, into: &graph)
            default:
                let format = LightingEffect.spreadFormat(source, textures.destination)
                let selected = try LightingEffect.extracted(
                    source, mask: image, selection: emission(in: frame.context), format: format, context: frame.context, session: textures.session, into: &graph)
                let rays = try textures.session.resources(of: Self.self, for: (source.width, source.height, format), in: graph) { allocator throws(RenderingError) in
                    try allocator.texture(width: source.width, height: source.height, pixelFormat: format, label: "Light.Rays")
                }
                let settings = LightingEffect.join(frame.context, source: source, destination: textures.destination, intensity: 1)
                try EffectLibrary.encode(
                    march.passes(from: selected, into: rays) + ImageOptics.glareJoin(source, spread: rays, into: textures.destination, settings: settings, tint: color), into: &graph,
                    label: "Effects.LightRays")
            }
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

        public func encode(_ textures: EffectTextures, image _: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            try Limited(base: field(in: frame.context), limit: limit).encode(textures, in: frame, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct RadianceCascades: DrawnEffect {
        public var reach: CGFloat = 32
        public var intensity: CGFloat = 0.65
        public var emissionThreshold: CGFloat = 0.55
        public var knee: CGFloat = 0.25
        public var falloff: CGFloat = 0.08
        public var probeSpacing: Int = 4
        public var levels: Int = 2

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let extent = max(Float(reach), 0)
            let rays = 1 << (2 * min(max(1, levels), 6))
            let steps = min(Float(max(1, frame.budget.maxBlurTaps)), max(1, (extent / Float(max(1, probeSpacing))).rounded(.up)))
            let record = shader_gathered_light(
                reach: extent, intensity: Float(max(0, intensity)), falloff: Float(max(0, falloff)), threshold: Float(max(emissionThreshold, 0)), relative: 0, knee: Float(max(0, knee)), occlusion: 0,
                spill: 1, rays: UInt32(min(rays, frame.budget.maxBlurTaps + 4, Int(shader_most_gather_rays))), steps: UInt32(min(steps, Float(shader_most_gather_steps))))
            return EffectDraw(LightFunction.gathered, record, reach: .square(record.reach))
        }

        public func encode(_ textures: EffectTextures, image _: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
            let source = try textures.content()
            try LightingEffect.illuminate(
                source: source, destination: textures.destination, reach: reach, gain: intensity, threshold: emissionThreshold, knee: knee, occlusion: 0, falloff: falloff, spacing: probeSpacing,
                levels: levels, context: frame.context, budget: frame.budget, session: textures.session, into: &graph)
        }
    }

    @MemberwiseInit(.public) public struct IndirectLighting: DrawnEffect {
        public var radius: CGFloat = 14
        public var aoStrength: CGFloat = 0.45
        public var bounceStrength: CGFloat = 0.35
        public var falloff: CGFloat = 0.08
        public var probeSpacing: Int = 4
        public var levels: Int = 2

        public func draw(in frame: EffectFrame) -> EffectDraw {
            let record = shader_gathered_light(
                reach: max(Float(radius), 0), intensity: Float(max(0, bounceStrength)), falloff: Float(max(0, falloff)), threshold: 0, relative: 1, knee: 0,
                occlusion: Float(min(max(aoStrength, 0), 1)), spill: 0, rays: UInt32(min(8, frame.budget.maxBlurTaps + 4)), steps: UInt32(min(max(1, frame.budget.maxBlurTaps), 4)))
            return EffectDraw(LightFunction.gathered, record, reach: .square(record.reach))
        }

        public func encode(_ textures: EffectTextures, image _: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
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
