internal import ConcurrencyExtras
public import CoreGraphics
public import EffectsLayout
public import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum CoverageFunction: String, EffectFunction {
    case coverage

    var usage: Shader.UsageType { .colorEffect }
}

public indirect enum Coverage: DrawnEffect {
    public enum ImageFit: UInt8, Equatable, Sendable {
        case stretch
        case contain
        case cover

        internal var kind: shader_coverage_kind {
            switch self {
            case .stretch: .stretched
            case .contain: .contained
            case .cover: .covering
            }
        }
    }

    public struct Raster: Sendable {
        public enum Values: Sendable {
            case coverage
            case signedDistance(featherInTexels: Float = 1)
        }

        public let texture: any MTLTexture
        public let pixelExtent: CGRect
        public let fit: ImageFit
        public let channel: shader_texture_channel
        public let values: Values

        public init(_ texture: any MTLTexture, pixelExtent: CGRect? = nil, fit: ImageFit = .stretch, channel: shader_texture_channel? = nil, values: Values = .coverage) {
            self.texture = texture
            self.pixelExtent = pixelExtent ?? CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
            self.fit = fit
            self.values = values
            let defaultChannel: shader_texture_channel =
                switch values {
                case .signedDistance: .red
                case .coverage: texture.pixelFormat.defaultCoverageChannel
                }
            self.channel = channel ?? defaultChannel
        }
    }

    public struct Drawing: Equatable, Sendable {
        fileprivate let id: ConcurrencyExtras.AnyHashableSendable
        fileprivate let content: @Sendable (inout GraphicsContext, CGSize) -> Void

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    case constant(Float)
    case linear(start: UnitPoint, end: UnitPoint)
    case roundedRectangle(center: UnitPoint, halfExtent: CGSize, radius: CGFloat, feather: CGFloat)
    case focal(center: UnitPoint = .center, extent: CGFloat = 0.15, aspect: CGFloat = 1, feather: CGFloat = 0.25, power: CGFloat = 2)
    case clouds(scale: CGFloat = 0.3, octaves: Int = 3, drift: CGVector = .zero, seed: UInt32 = 0)
    case clusters(spacing: CGFloat = 0.34, size: CGFloat = 0.075, share: CGFloat = 0.6, seed: UInt32 = 0)
    case light(ClosedRange<Float>, softness: Float = 0.1)
    case image(Image, fit: ImageFit = .stretch)
    case drawing(Drawing)
    case inverse(Coverage)

    public static let whole = Self.constant(1)
    public static let highlights = Self.light(0.8...1, softness: 0.2)
    public static let shadows = Self.light(0...0.2, softness: 0.2)

    public static func drawing(id: some Hashable & Sendable, _ content: @escaping @Sendable (inout GraphicsContext, CGSize) -> Void) -> Self {
        .drawing(Drawing(id: ConcurrencyExtras.AnyHashableSendable(id), content: content))
    }

    public var drivers: EffectDriver {
        switch self {
        case .clouds(_, _, let drift, _) where drift != .zero: .clock
        case .inverse(let coverage): coverage.drivers
        case .constant, .linear, .focal, .roundedRectangle, .clouds, .clusters, .light, .image, .drawing: []
        }
    }

    internal var needsLight: Bool {
        switch self {
        case .light: true
        case .inverse(let coverage): coverage.needsLight
        default: false
        }
    }

    fileprivate var pictured: Self? {
        switch self {
        case .image, .drawing: self
        case .inverse(let coverage): coverage.pictured
        case .constant, .linear, .focal, .roundedRectangle, .clouds, .clusters, .light: nil
        }
    }

    internal var readsPicture: Bool { pictured != nil }

    internal var pictureFit: ImageFit? {
        switch pictured {
        case .image(_, let fit)?: fit
        case .drawing?: .stretch
        default: nil
        }
    }

    internal func picture(in size: CGSize) -> (image: Image, fit: ImageFit)? {
        switch pictured {
        case .image(let image, let fit)?: (image, fit)
        case .drawing(let drawing)?: (Image(size: size) { context in drawing.content(&context, size) }, .stretch)
        default: nil
        }
    }

    public func draw(in frame: EffectFrame) -> EffectDraw { EffectDraw(CoverageFunction.coverage, record(at: frame.context.time), images: [picture(in: frame.bounds.size)?.image]) }

    internal func record(at time: Double) -> shader_coverage {
        func shaped(_ kind: shader_coverage_kind, _ shape: SIMD4<Float> = .zero, radius: CGFloat = 0, feather: CGFloat = 0, seed: UInt32 = 0) -> shader_coverage {
            shader_coverage(shape: shape, kind: kind, inverted: 0, radius: Float(max(radius, 0)), feather: Float(max(feather, 0)), seed: seed)
        }
        switch self {
        case .constant(let share): return shaped(.constant, SIMD4(share, 0, 0, 0))
        case .linear(let start, let end): return shaped(.linear, SIMD4(Float(start.x), Float(start.y), Float(end.x), Float(end.y)))
        case .focal(let center, let extent, let aspect, let feather, let power):
            return shaped(.focal, SIMD4(Float(center.x), Float(center.y), Float(max(0, aspect)), Float(max(1, power))), radius: extent, feather: feather)
        case .roundedRectangle(let center, let extent, let radius, let feather):
            return shaped(.rounded, SIMD4(Float(center.x), Float(center.y), Float(max(extent.width, 0)), Float(max(extent.height, 0))), radius: radius, feather: feather)
        case .clouds(let scale, let octaves, let drift, let seed):
            return shaped(.clouds, SIMD4(Float(max(scale, 0.01)), Float(min(max(octaves, 1), 8)), Float(drift.dx * time), Float(drift.dy * time)), seed: seed)
        case .clusters(let spacing, let size, let share, let seed):
            let cell = max(spacing, 0.02)
            return shaped(.clusters, SIMD4(Float(cell), Float(min(max(size, 0), cell * 0.5)), Float(share), 0), seed: seed)
        case .light(let range, let softness):
            let open = SIMD2(range.lowerBound > 0 ? range.lowerBound : -.infinity, range.upperBound < 1 ? range.upperBound : .infinity)
            return shaped(.light, SIMD4(open.x, open.y, 0, 0), feather: CGFloat(softness))
        case .image(_, let fit): return shaped(fit.kind)
        case .drawing: return shaped(.stretched)
        case .inverse(let coverage):
            let held = coverage.record(at: time)
            return shader_coverage(shape: held.shape, kind: held.kind, inverted: 1 - held.inverted, radius: held.radius, feather: held.feather, seed: held.seed)
        }
    }
}

public struct Varying: Equatable, Sendable, ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral {
    public var value: Double
    public var follows: Coverage?
    public var least: Double

    public init(_ value: Double, follows: Coverage? = nil, least: Double = 0) {
        self.value = value
        self.follows = follows
        self.least = least
    }

    public init(floatLiteral value: Double) { self.init(value) }

    public init(integerLiteral value: Int) { self.init(Double(value)) }

    internal var modulation: Coverage? {
        switch value {
        case 0: nil
        case _ where least.isFinite && least >= 1: nil
        default: follows
        }
    }

    internal func record(at time: Double, scale: Double = 1, textured: Bool = false) -> shader_varying {
        let held = least.isFinite ? min(max(least, -1), 1) : 0
        let projected = Float(value * scale)
        let magnitude = projected.isFinite ? projected : 0
        let white = Coverage.whole.record(at: time)
        return switch follows?.record(at: time) {
        case _ where magnitude == 0 || held == 1: shader_varying(coverage: white, value: magnitude, least: 1)
        case nil where textured: shader_varying(coverage: .init(shape: .zero, kind: .stretched, inverted: 0, radius: 0, feather: 0, seed: 0), value: magnitude, least: Float(held))
        case let shape? where shape.kind == .constant:
            {
                let level = min(max(shape.shape.x, 0), 1)
                let share = Double(shape.inverted == 0 ? level : 1 - level)
                return shader_varying(coverage: white, value: Float(Double(magnitude) * (held + (1 - held) * share)), least: 1)
            }()
        case let shape: shader_varying(coverage: shape ?? white, value: magnitude, least: Float(held))
        }
    }
}

extension shader_varying {
    internal func picture(_ image: (any MTLTexture)?, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> (any MTLTexture)? {
        switch coverage.kind {
        case .stretched, .contained, .covering:
            try RenderingError.require(image != nil, .requiredInput)
            return try image.map { texture throws(RenderingError) in
                try Coverage.Raster(texture).mask(fit: nil, over: texture, session: session.instance(ObjectIdentifier(Self.self)), into: &graph).texture
            }
        default: return nil
        }
    }

    internal func mask(
        over source: any MTLTexture, image: (any MTLTexture)?, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> (any MTLTexture)? {
        switch coverage.kind {
        case .constant: return nil
        default:
            let input = try picture(image, session: session, into: &graph)
            let field = try graph.effectTexture(like: source, format: .r16Float, label: "Effects.Coverage")
            let working = context.withTime(context.time, destination: context.destination.stored(in: source.pixelFormat))
            try EffectDraw(CoverageFunction.coverage, coverage).encode(source: source, destination: field, context: working, into: &graph, image: input)
            return field
        }
    }
}

@MemberwiseInit(.public) public struct Scatter: Hashable, Sendable {
    public enum Spread: Equatable, Sendable {
        case fixed
        case uniform(ClosedRange<Float>)
        case normal(mean: Float = 1, deviation: Float, within: ClosedRange<Float> = 0...4)
        case logNormal(median: Float = 1, deviation: Float, within: ClosedRange<Float> = 0...8)
        case power(exponent: Float, within: ClosedRange<Float>)
        case gamma(shape: Float, scale: Float, within: ClosedRange<Float> = 0...8)
        case poisson(mean: Float, within: ClosedRange<Float> = 0...16)
        case rain(millimetersPerHour: Float, unitsPerMeter: Float, within: ClosedRange<Float>)

        fileprivate var record: metal_distribution_parameters {
            switch self {
            case .fixed: .fixed
            case .uniform(let range): metal_distribution_parameters(law: .uniform, within: range)
            case .normal(let mean, let deviation, let range): metal_distribution_parameters(law: .normal, location: mean, spread: deviation, within: range)
            case .logNormal(let median, let deviation, let range): metal_distribution_parameters(law: .log_normal, location: median, spread: deviation, within: range)
            case .power(let exponent, let range): metal_distribution_parameters(law: .power, spread: exponent, within: range)
            case .gamma(let shape, let scale, let range): metal_distribution_parameters(law: .gamma, location: scale, spread: shape, within: range)
            case .poisson(let mean, let range): metal_distribution_parameters(law: .poisson, location: mean, within: range)
            case .rain(let rate, let units, let range): metal_distribution_parameters(law: .marshall_palmer, location: rate, spread: units, within: range)
            }
        }
    }

    @MemberwiseInit(.public) public struct Attitude: Equatable, Sendable {
        public var turn: SIMD3<Float> = .zero
        public var spread: SIMD3<Float> = .zero
        public var rate: SIMD3<Float> = .zero

        fileprivate var record: metal_attitude_parameters { metal_attitude_parameters(turn: .init(turn), spread: .init(spread), rate: .init(rate)) }
    }

    @MemberwiseInit(.public) public struct Motion: Equatable, Sendable {
        public var launch: Double = 0
        public var fall: SIMD2<Float> = .zero
        public var wander: Double = 0
        public var wanderRate: Double = 0
    }

    public var spacing: Double
    public var size: Varying
    public var density: Varying = 0.35
    public var brightness: Varying = 0
    public var evenness: Double = 0
    public var levels: Int = 1
    public var growth: Double = 0
    public var rise: Double = 0
    public var life: Double = 0
    public var onset: Double = 0.5
    public var parallax: Double = 0
    public var seed: UInt32 = 0
    public var sizes: Spread? = nil
    public var gains: Spread? = nil
    public var variation: SIMD2<Float> = .zero
    public var attitude: Attitude = .init()
    public var motion: Motion = .init()
    public var separation: Double? = nil
    public var attractor: Coverage? = nil
    public var attraction: Double = 0
    public var layers: Int = 1
    public var recession: Double = 1

    public func hash(into hasher: inout Hasher) {
        hasher.combine(spacing)
        hasher.combine(seed)
    }

    private var coverages: [Coverage] { [density, size, brightness].compactMap(\.follows) + [attractor].compactMap(\.self) }

    internal var needsLight: Bool { coverages.contains(where: \.needsLight) }
    internal var readsPicture: Bool { coverages.contains(where: \.readsPicture) }

    internal func pictures(in size: CGSize, with other: Self? = nil) -> [Image] {
        let sources = (coverages + (other?.coverages ?? [])).compactMap(\.pictured)
        return sources.enumerated().filter { index, source in sources.firstIndex(of: source) == index }.compactMap { _, source in source.picture(in: size)?.image }
    }

    public var drivers: EffectDriver { coverages.reduce(life > 0 || motion.wander > 0 || attitude.rate != .zero ? .clock : []) { drivers, coverage in drivers.union(coverage.drivers) } }

    var effectiveLevels: Int { min(max(levels, 1), Int(metal_scatter_levels)) }
    var effectiveSpacing: Double {
        let pitch = Float(spacing)
        return Double(pitch.isFinite ? max(pitch, .ulpOfOne) : .ulpOfOne)
    }

    internal func record(
        at time: Double, travel: SIMD2<Float> = .zero, zoom: Double? = nil, stream: Any.Type = Scatter.self,
        masks: (density: Bool, size: Bool, gain: Bool, attractor: Bool) = (false, false, false, false)
    ) -> shader_scatter {
        let levels = effectiveLevels
        let cell = effectiveSpacing
        func finite(_ value: Double) -> Float {
            let packed = Float(value)
            return packed.isFinite ? packed : 0
        }
        let growth = finite(growth)
        let rise = finite(rise)
        func graded(_ stops: Float) -> metal_distribution_parameters {
            let span = exp2(stops * Float(levels))
            return stops == 0 ? .fixed : metal_distribution_parameters(law: .power, spread: 2 / stops, least: min(1, span), most: max(1, span))
        }
        let evenness = min(max(finite(evenness), 0), 1)
        let density = Varying(min(max(self.density.value, 0), 1), follows: self.density.follows, least: self.density.least).record(at: time, textured: masks.density)
        let largest = 2 * cell * exp2(-max(0, Double(growth)) - max(0, Double(growth) - 1) * Double(levels - 1))
        let radius = Varying(min(max(size.value, 0), largest), follows: size.follows, least: size.least).record(at: time, textured: masks.size)
        let gain = Varying(exp2(brightness.value), follows: brightness.follows, least: brightness.least).record(at: time, textured: masks.gain)
        let pull = Varying(1, follows: attractor).record(at: time, textured: masks.attractor)
        func number(_ value: shader_varying) -> metal_varying_parameters { metal_varying_parameters(coverage: .init(), value: value.value, least: value.coverage.kind == .constant ? 1 : value.least) }
        var elements = metal_scatter_parameters(density: number(density), size: number(radius), gain: number(gain), spacing: Float(cell), levels: UInt32(levels))
        elements.attractor = number(pull)
        elements.size_spread = sizes?.record ?? graded(growth)
        elements.gain_spread = gains?.record ?? graded(rise)
        elements.ranks = SIMD4(growth < 0 ? -1 : 1, rise < 0 ? -1 : 1, 0, 0)
        elements.variation = variation
        elements.attitude = attitude.record
        elements.seed = metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: stream)
        elements.travel = travel
        elements.fall = motion.fall
        elements.evenness = evenness
        elements.separation = separation.map { share in min(max(finite(share), 0), 1) * Float(cell) } ?? evenness * Float(cell)
        elements.attraction = pull.coverage.kind == .constant ? 0 : finite(attraction)
        elements.launch = max(0, finite(motion.launch))
        elements.wander = max(0, finite(motion.wander))
        elements.wander_rate = max(0, finite(motion.wanderRate))
        elements.lifetime = max(0, finite(life))
        elements.onset = min(max(finite(onset), 0), 1)
        elements.time = finite(time)
        elements.zoom = finite(zoom ?? 0)
        elements.parallax = finite(parallax)
        elements.recession = max(1, finite(recession))
        elements.layers = UInt32(min(max(layers, 1), Int(metal_scatter_layers)))
        elements.fade = self.density.follows?.drivers.contains(.clock) == true ? 0.1 : 0
        elements.flying = zoom == nil ? 0 : 1
        return shader_scatter(density: density.coverage, size: radius.coverage, gain: gain.coverage, attractor: pull.coverage, elements: elements)
    }
}

extension metal_scatter_parameters {
    fileprivate init(density: metal_varying_parameters, size: metal_varying_parameters, gain: metal_varying_parameters, spacing: Float, levels: UInt32) {
        self.init()
        self.density = density
        self.size = size
        self.gain = gain
        self.spacing = spacing
        self.levels = levels
    }
}

extension metal_distribution_parameters {
    internal static let fixed = Self(law: .fixed, least: 0, most: 1)

    internal init(law: metal_distribution_code, location: Float = 0, spread: Float = 0, least: Float, most: Float) {
        self.init(table: .init(), law: law, location: location, spread: spread, least: least, most: most, reserved: 0)
    }

    fileprivate init(law: metal_distribution_code, location: Float = 0, spread: Float = 0, within range: ClosedRange<Float>) {
        self.init(law: law, location: location, spread: spread, least: range.lowerBound, most: range.upperBound)
    }
}

extension BlendingSpace {
    internal func blending(_ mode: Blending_mode_code) -> Blending_parameters {
        switch Result(catching: { () throws(RenderingError) in try parameters(mode) }) {
        case .success(let stated): stated
        case .failure: Blending_parameters(mode: mode, space: .blending_space_code_display, white: 1, grey: 0, latitude: 0, luminance: .init(x: 0, y: 0, z: 0))
        }
    }
}

public struct EffectLimit: Equatable, Sendable {
    internal struct Prepared: Sendable {
        let record: shader_limit
        let texture: (any MTLTexture)?
        var keepsReach = false

        var amount: shader_varying {
            let level = min(max(record.coverage.shape.x, 0), 1)
            let covered = record.coverage.inverted == 0 ? level : 1 - level
            return switch (record.least, record.coverage.kind) {
            case (1, _): shader_varying(coverage: record.coverage, value: record.mix, least: 1)
            case (_, .constant): shader_varying(coverage: record.coverage, value: record.mix * (record.least + (1 - record.least) * covered), least: 1)
            default: shader_varying(coverage: record.coverage, value: record.mix, least: record.least)
            }
        }

        func composite(_ picture: any MTLTexture, over source: any MTLTexture, into destination: any MTLTexture, frame: shader_effect_frame, presented: shading_color_encoding) -> Pass {
            EffectLibrary.pass("limited_image", textures: [destination, source, texture, picture], buffers: [.value(frame), .value(record), .value(frame.encoding), .value(presented)])
        }
    }

    public let coverage: Coverage
    public let least: Double
    public let mix: Double
    public let blend: Blending_mode_code
    public let space: BlendingSpace
    public let keepsReach: Bool

    public init(
        coverage: Coverage = .whole, least: Double = 0, mix: Double = 1, blend: Blending_mode_code = .blending_mode_code_normal, space: BlendingSpace = .display(), keepsReach: Bool = false
    ) {
        self.coverage = coverage
        self.least = least.isFinite ? min(max(least, 0), 1) : 0
        self.mix = mix.isFinite ? min(max(mix, 0), 1) : 0
        self.blend = blend
        self.space = space
        self.keepsReach = keepsReach
    }

    internal var usesPicture: Bool { mix > 0 && least < 1 && coverage.readsPicture }

    internal func record(at time: Double, fit: Coverage.ImageFit? = nil) -> shader_limit {
        var shape = coverage.record(at: time)
        shape.kind = fit.map(\.kind) ?? shape.kind
        return shader_limit(coverage: shape, mix: Float(mix), blending: space.blending(blend), least: Float(least))
    }

    internal func prepare(
        _ raster: Coverage.Raster?, over destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> Prepared {
        try RenderingError.require(!usesPicture || raster != nil, .requiredInput)
        let activeRaster = mix > 0 && least < 1 ? raster : nil
        let mask = try activeRaster.map { raster throws(RenderingError) in try raster.mask(fit: coverage.pictureFit, over: destination, session: session, into: &graph) }
        return Prepared(record: record(at: context.time, fit: mask?.fit), texture: mask?.texture, keepsReach: keepsReach)
    }
}

public struct Limited<Base: Effect>: Effect {
    public let base: Base
    public let limit: EffectLimit

    public var drivers: EffectDriver { base.drivers.union(limit.coverage.drivers) }
    public var authoredColors: Set<Color> { base.authoredColors }
    public var degradesOnReduceTransparency: Bool { base.degradesOnReduceTransparency }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Effect {
    public func limited(
        to coverage: Coverage = .whole, least: Double = 0, mix: Double = 1, blend: Blending_mode_code = .blending_mode_code_normal, space: BlendingSpace = .display(), keepsReach: Bool = false
    ) -> Limited<Self> { Limited(base: self, limit: EffectLimit(coverage: coverage, least: least, mix: mix, blend: blend, space: space, keepsReach: keepsReach)) }
}

extension EffectTextures {
    public func share(of value: Varying = 1, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> EffectShare {
        let source = try content()
        let own = value.record(at: frame.context.time)
        let amount = limit?.amount ?? Varying(1).record(at: frame.context.time)
        switch (own.least, amount.least) {
        case (1, 1): return EffectShare(value: Double(own.value * amount.value))
        default: return try EffectShare(value: Double(own.value), picture: shared(own, amount, format: .r16Float, over: source, in: frame, into: &graph))
        }
    }

    private func shared(
        _ own: shader_varying, _ amount: shader_varying, format: MTLPixelFormat, over source: any MTLTexture, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> any MTLTexture {
        let image = try own.picture(picture, session: session, into: &graph)
        let share = try graph.effectTexture(like: destination, format: format, label: "Effects.Share")
        let placed = shader_effect_frame(frame.context, in: source.pixelFormat, size: 0)
        let number = shader_varying(coverage: own.coverage, value: 1, least: own.least)
        let pass = EffectLibrary.pass("effect_share", textures: [share, source, image, limit?.texture], buffers: [.value(placed), .value(number), .value(amount)])
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.Share")
        return share
    }

    internal func settledLimit(in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> EffectLimit.Prepared? {
        switch limit {
        case let limit? where limit.record.coverage.kind == .light:
            let source = try content()
            let share = try shared(Varying(1).record(at: frame.context.time), limit.amount, format: .rgba16Float, over: source, in: frame, into: &graph)
            var record = limit.record
            (record.coverage, record.mix, record.least) = (shader_coverage(shape: .zero, kind: .stretched, inverted: 0, radius: 0, feather: 0, seed: 0), 1, 0)
            return EffectLimit.Prepared(record: record, texture: share, keepsReach: limit.keepsReach)
        case let limit: return limit
        }
    }

    internal func mixed(
        in frame: EffectFrame, into graph: inout PassGraph, _ draw: (Self, EffectFrame, inout PassGraph) throws(RenderingError) -> Void
    ) throws(RenderingError) {
        switch limit {
        case nil: try draw(self, frame, &graph)
        case let limit?:
            let source = try content()
            let format: MTLPixelFormat = destination.pixelFormat == .rgba32Float ? .rgba32Float : .rgba16Float
            let altered = try graph.effectTexture(like: destination, format: format, label: "Effects.Limited", usage: [.shaderRead, .shaderWrite, .renderTarget])
            let working = frame.context.withTime(frame.context.time, destination: frame.context.destination.stored(in: source.pixelFormat))
            try draw(Self(source: source, picture: picture, destination: altered, session: session), frame.with(context: working), &graph)
            let placed = shader_effect_frame(frame.context, in: source.pixelFormat, size: 0)
            let presented = frame.context.destination.stored(in: destination.pixelFormat).displayEncoding
            try EffectLibrary.encode([limit.composite(altered, over: source, into: destination, frame: placed, presented: presented)], into: &graph, label: "Effects.Limited")
        }
    }
}

// --- [LIMITED_VIEWS]

extension Limited: Equatable where Base: Equatable {}

extension Limited: SurfaceEffect where Base: DrawnEffect {
    public var resolvesOverTime: Bool { base.resolvesOverTime }

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        let passes = base.passes(context: context, budget: budget)
        let surfaces = passes.compactMap { pass -> EffectPass? in
            switch pass {
            case .inline: nil
            case .surface(let placement, let configuration, let cadence, let pipelines, _, let encode):
                .surface(placement, configuration: configuration, cadence: cadence, pipelines: pipelines, within: limit, encode: encode)
            }
        }
        let steps = limit.coverage.needsLight ? 1 : base.count(context: context, budget: budget)
        let inline: [EffectPass] = (0..<(passes.count > surfaces.count ? steps : 0)).map { index in
            .inline { bounds in
                let frame = EffectFrame(bounds: bounds, context: context, budget: budget)
                let draw = steps == 1 ? base.draw(in: frame) : base.draws(in: frame)[index]
                return draw.limited(by: limit, at: context.time, in: bounds.size).inline(in: frame, passes: steps)
            }
        }
        return inline + surfaces
    }
}

extension Limited: InlineSurfaceEffect where Base: DrawnEffect {
    public func inlinePass(in frame: EffectFrame) -> InlinePass { base.draw(in: frame).limited(by: limit, at: frame.context.time, in: frame.bounds.size).inline(in: frame) }
}

extension Limited: FiniteSurfaceEffect where Base: DrawnEffect {
    internal func animationWindows(in frame: EffectFrame) -> [Range<Double>]? { limit.coverage.drivers.contains(.clock) ? nil : (base as? any FiniteSurfaceEffect)?.animationWindows(in: frame) }
}

// --- [LIMITED_TEXTURES]

extension Limited: ComputeEffect, MaskedEffect where Base: ComputeEffect {
    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.unmasked.content()
        try textures.destination.requireExtent(of: [source])
        let reads = [source, textures.picture, textures.mask?.texture].compactMap(\.self)
        try RenderingError.require(([textures.destination] + reads).allSatisfy { $0.device === textures.session.device } && textures.session.device === graph.commandQueue.device, .sameDevice)
        func rendered() throws(RenderingError) -> any MTLTexture {
            let overlaps = reads.contains { StorageIdentity.overlaps($0, textures.destination) }
            let target = try overlaps ? graph.effectTexture(like: textures.destination, label: "Effects.Limited.Destination") : textures.destination
            let limited = try textures.limited(
                by: limit.prepare(textures.mask, over: target, context: frame.context, session: textures.session, into: &graph), into: target)
            switch base.appliesLimit && !(limit.keepsReach && base is any RenderedEffect) {
            case true: try base.encode(limited, in: frame, into: &graph)
            case false: try limited.mixed(in: frame, into: &graph) { textures, frame, graph throws(RenderingError) in try base.encode(textures, in: frame, into: &graph) }
            }
            return target
        }
        let result = try limit.mix > 0 ? rendered() : source
        try graph.transferEffect(result, into: textures.destination, context: frame.context)
    }
}

// --- [RASTERS]

extension Coverage.Raster {
    internal func mask(
        fit override: Coverage.ImageFit?, over destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) -> (texture: any MTLTexture, fit: Coverage.ImageFit) {
        let raster = try record(fit: override)
        let isWhole = raster.extent == SIMD4(0, 0, Float(texture.width), Float(texture.height)) && channel == .alpha && raster.feather == 0
        return try isWhole ? (texture, override ?? fit) : (baked(raster, over: destination, session: session, into: &graph), .stretch)
    }

    private func baked(_ raster: shader_blur_raster, over destination: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let mask = try session.resources(of: Self.self, for: (destination.width, destination.height), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: destination.width, height: destination.height, pixelFormat: .rgba16Float, label: "Effects.Coverage.Raster")
        }
        try EffectLibrary.encode([EffectLibrary.pass("coverage_raster", textures: [mask, texture], buffers: [.value(raster)])], into: &graph, label: "Effects.Coverage.Raster")
        return mask
    }

    internal func record(fit override: Coverage.ImageFit? = nil) throws(RenderingError) -> shader_blur_raster {
        let format = texture.pixelFormat
        try RenderingError.require(format.isColor || format.defaultCoverageChannel == .red || format == .a8Unorm, .pixelFormat(format))
        let bounds = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        try RenderingError.require(pixelExtent.width > 0 && pixelExtent.height > 0 && pixelExtent.integral == pixelExtent && bounds.contains(pixelExtent), .region)
        let feather: Float =
            switch values {
            case .coverage: 0
            case .signedDistance where ![.r16Float, .r32Float, .rg16Float, .rg32Float, .rgba16Float, .rgba32Float].contains(texture.pixelFormat): throw .unmet(.pixelFormat(texture.pixelFormat))
            case .signedDistance(let width) where width.isFinite && width > 0: width
            case .signedDistance: throw .unmet(.parameters)
            }
        return shader_blur_raster(
            extent: SIMD4(Float(pixelExtent.minX), Float(pixelExtent.minY), Float(pixelExtent.width), Float(pixelExtent.height)), fit: (override ?? fit).kind, channel: channel, feather: feather)
    }
}

extension MTLPixelFormat {
    fileprivate var isColor: Bool {
        switch self {
        case .rgba8Unorm, .rgba8Unorm_srgb, .bgra8Unorm, .bgra8Unorm_srgb, .rgb10a2Unorm, .bgr10a2Unorm, .rgba16Unorm, .rgba16Float, .rgba32Float, .bgr10_xr, .bgr10_xr_srgb, .bgra10_xr,
            .bgra10_xr_srgb:
            true
        default: false
        }
    }

    internal var defaultCoverageChannel: shader_texture_channel {
        switch self {
        case .r8Unorm, .r8Unorm_srgb, .r8Snorm, .r16Unorm, .r16Snorm, .r16Float, .r32Float, .rg8Unorm, .rg8Unorm_srgb, .rg8Snorm, .rg16Unorm, .rg16Snorm, .rg16Float, .rg32Float: .red
        default: .alpha
        }
    }
}
