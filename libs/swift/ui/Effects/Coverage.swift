public import CoreGraphics
public import EffectsLayout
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

        internal var kind: CoverageKind {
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
        public let channel: TextureChannel
        public let values: Values

        public init(_ texture: any MTLTexture, pixelExtent: CGRect, fit: ImageFit = .stretch, channel: TextureChannel? = nil, values: Values = .coverage) {
            self.texture = texture
            self.pixelExtent = pixelExtent
            self.fit = fit
            self.values = values
            let defaultChannel: TextureChannel =
                switch values {
                case .signedDistance: .red
                case .coverage: texture.pixelFormat.defaultCoverageChannel
                }
            self.channel = channel ?? defaultChannel
        }

        internal func geometry() throws(RenderingError) -> SIMD4<Float> {
            let size = pixelExtent.size
            let origin = pixelExtent.origin
            let bounds = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
            try RenderingError.require(size.width > 0 && size.height > 0 && pixelExtent.integral == pixelExtent && bounds.contains(pixelExtent), .region)
            return SIMD4(Float(origin.x), Float(origin.y), Float(size.width), Float(size.height))
        }
    }

    case constant(Float)
    case linear(start: UnitPoint, end: UnitPoint)
    case roundedRectangle(center: UnitPoint, halfExtent: CGSize, radius: CGFloat, feather: CGFloat)
    case focal(center: UnitPoint = .center, extent: CGFloat = 0.15, aspect: CGFloat = 1, feather: CGFloat = 0.25, power: CGFloat = 2)
    case clouds(scale: CGFloat = 0.3, octaves: Int = 3, drift: CGVector = .zero, seed: UInt32 = 0)
    case clusters(spacing: CGFloat = 0.34, size: CGFloat = 0.075, share: CGFloat = 0.6, seed: UInt32 = 0)
    case light(ClosedRange<Float>, softness: Float = 0.1)
    case image(Image, fit: ImageFit = .stretch)
    case inverse(Coverage)

    public static let whole = Self.constant(1)
    public static let highlights = Self.light(0.8...1, softness: 0.2)
    public static let shadows = Self.light(0...0.2, softness: 0.2)

    public var drivers: EffectDriver {
        switch self {
        case .clouds(_, _, let drift, _) where drift != .zero: .clock
        case .inverse(let coverage): coverage.drivers
        case .constant, .linear, .focal, .roundedRectangle, .clouds, .clusters, .light, .image: []
        }
    }

    internal var needsLight: Bool {
        switch self {
        case .light: true
        case .inverse(let coverage): coverage.needsLight
        default: false
        }
    }

    internal var picture: (image: Image, fit: ImageFit)? {
        switch self {
        case .image(let image, let fit): (image, fit)
        case .inverse(let coverage): coverage.picture
        case .constant, .linear, .focal, .roundedRectangle, .clouds, .clusters, .light: nil
        }
    }

    public func draw(in _: CGSize, context: EffectContext, budget _: EffectBudget) -> EffectDraw { EffectDraw(CoverageFunction.coverage, record(at: context.time), images: [picture?.image]) }

    internal func record(at time: Double) -> CoverageRecord {
        func shaped(_ kind: CoverageKind, _ shape: SIMD4<Float> = .zero, radius: CGFloat = 0, feather: CGFloat = 0, seed: UInt32 = 0) -> CoverageRecord {
            CoverageRecord(shape: shape, kind: kind, inverted: 0, radius: Float(max(radius, 0)), feather: Float(max(feather, 0)), seed: seed)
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
        case .inverse(let coverage):
            let held = coverage.record(at: time)
            return CoverageRecord(shape: held.shape, kind: held.kind, inverted: 1 - held.inverted, radius: held.radius, feather: held.feather, seed: held.seed)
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

    internal func record(at time: Double, scale: Double = 1, textured: Bool = false) -> VaryingRecord {
        let held = least.isFinite ? min(max(least, -1), 1) : 0
        let projected = Float(value * scale)
        let magnitude = projected.isFinite ? projected : 0
        return switch follows {
        case nil where textured: VaryingRecord(coverage: .init(shape: .zero, kind: .stretched, inverted: 0, radius: 0, feather: 0, seed: 0), value: magnitude, least: Float(held))
        case .constant(let share)?: VaryingRecord(coverage: Coverage.whole.record(at: time), value: Float(Double(magnitude) * (held + (1 - held) * Double(min(max(share, 0), 1)))), least: Float(held))
        case nil, .some: VaryingRecord(coverage: (follows ?? .whole).record(at: time), value: magnitude, least: Float(held))
        }
    }
}

public struct Scatter: Equatable, Sendable {
    public var spacing: Double
    public var size: Varying
    public var density: Varying
    public var brightness: Varying
    public var evenness: Double
    public var levels: Int
    public var growth: Double
    public var rise: Double
    public var life: Double
    public var onset: Double
    public var parallax: Double
    public var seed: UInt32

    public init(
        spacing: Double, size: Varying, density: Varying = 0.35, brightness: Varying = 0, evenness: Double = 0, levels: Int = 1, growth: Double = 0, rise: Double = 0, life: Double = 0,
        onset: Double = 0.5, parallax: Double = 0, seed: UInt32 = 0
    ) {
        self.spacing = spacing
        self.size = size
        self.density = density
        self.brightness = brightness
        self.evenness = evenness
        self.levels = levels
        self.growth = growth
        self.rise = rise
        self.life = life
        self.onset = onset
        self.parallax = parallax
        self.seed = seed
    }

    private var coverages: [Coverage] { [density, size, brightness].compactMap(\.follows) }

    internal var needsLight: Bool { coverages.contains(where: \.needsLight) }
    internal var pictures: [Image] { coverages.compactMap { $0.picture?.image } }

    public var drivers: EffectDriver { coverages.reduce(life > 0 ? .clock : []) { drivers, coverage in drivers.union(coverage.drivers) } }

    var effectiveLevels: Int { min(max(levels, 1), UInt32.bitWidth) }
    var effectiveSpacing: Double {
        let pitch = Float(spacing)
        return Double(pitch.isFinite ? max(pitch, .ulpOfOne) : .ulpOfOne)
    }

    internal func record(
        at time: Double, travel: SIMD2<Float> = .zero, zoom: Double? = nil, stream: Any.Type = Scatter.self, masks: (density: Bool, size: Bool, gain: Bool) = (false, false, false)
    ) -> ScatterRecord {
        let levels = effectiveLevels
        let cell = effectiveSpacing
        func finite(_ value: Double) -> Float {
            let packed = Float(value)
            return packed.isFinite ? packed : 0
        }
        let growth = finite(growth)
        let rise = finite(rise)
        func graded(_ stops: Float) -> DistributionParameters {
            let span = exp2(stops * Float(levels))
            return stops == 0 ? DistributionParameters() : DistributionParameters(law: .power, spread: 2 / stops, least: min(1, span), most: max(1, span))
        }
        let evenness = min(max(finite(evenness), 0), 1)
        let density = Varying(min(max(self.density.value, 0), 1), follows: self.density.follows, least: self.density.least).record(at: time, textured: masks.density)
        let largest = 2 * cell * exp2(-max(0, Double(growth)) - max(0, Double(growth) - 1) * Double(levels - 1))
        let radius = Varying(min(max(size.value, 0), largest), follows: size.follows, least: size.least).record(at: time, textured: masks.size)
        let gain = Varying(exp2(brightness.value), follows: brightness.follows, least: brightness.least).record(at: time, textured: masks.gain)
        func number(_ value: VaryingRecord) -> VaryingParameters { VaryingParameters(coverage: .init(), value: value.value, least: value.coverage.kind == .constant ? 1 : value.least) }
        var elements = ScatterParameters(density: number(density), size: number(radius), gain: number(gain), spacing: Float(cell), levels: UInt32(levels))
        elements.sizeSpread = graded(growth)
        elements.gainSpread = graded(rise)
        elements.ranks = SIMD4(growth < 0 ? -1 : 1, rise < 0 ? -1 : 1, 0, 0)
        elements.seed = SeedParameters(seed: Int32(bitPattern: seed), period: 0, stream: stream)
        elements.travel = travel
        elements.evenness = evenness
        elements.separation = evenness * Float(cell)
        elements.lifetime = max(0, finite(life))
        elements.onset = min(max(finite(onset), 0), 1)
        elements.time = finite(time)
        elements.zoom = finite(zoom ?? 0)
        elements.parallax = finite(parallax)
        elements.fade = self.density.follows?.drivers.contains(.clock) == true ? 0.1 : 0
        elements.flying = zoom == nil ? 0 : 1
        return ScatterRecord(density: density.coverage, size: radius.coverage, gain: gain.coverage, attractor: Coverage.whole.record(at: time), elements: elements)
    }
}

extension ScatterParameters {
    init(density: VaryingParameters, size: VaryingParameters, gain: VaryingParameters, spacing: Float, levels: UInt32) {
        self.init()
        self.density = density
        self.size = size
        self.gain = gain
        self.spacing = spacing
        self.levels = levels
        ranks = SIMD4(1, 1, 0, 0)
        layers = 1
        recession = 1
    }
}

extension DistributionParameters {
    init(law: Distribution, location: Float = 0, spread: Float = 0, least: Float = 0, most: Float = .infinity) {
        self.init(table: .init(), law: law, location: location, spread: spread, least: least, most: most, reserved: 0)
    }
}

extension SeedParameters {
    init(seed: Int32, period: UInt32, stream: Any.Type) {
        self.init(seed: seed, period: period, stream: String(reflecting: stream).utf8.reduce(2_166_136_261) { key, byte in (key ^ UInt32(byte)) &* 16_777_619 })
    }
}

public struct EffectLimit: Equatable, Sendable {
    public let coverage: Coverage
    public let mix: Double
    public let blend: ShaderBlendMode
    public let space: BlendingSpace

    public init(coverage: Coverage = .whole, mix: Double = 1, blend: ShaderBlendMode = .normal, space: BlendingSpace = .display()) {
        self.coverage = coverage
        self.mix = mix.isFinite ? min(max(mix, 0), 1) : 0
        self.blend = blend
        self.space = space
    }

    internal func record(at time: Double) -> LimitRecord { LimitRecord(coverage: coverage.record(at: time), mix: Float(mix), blending: space.parameters(blend)) }
}

public struct Limited<Base: DrawnEffect>: InlineSurfaceEffect, ComputeEffect, FiniteSurfaceEffect {
    public let base: Base
    public let limit: EffectLimit

    public var drivers: EffectDriver { base.drivers.union(limit.coverage.drivers) }
    public var authoredColors: Set<Color> { base.authoredColors }
    public var degradesOnReduceTransparency: Bool { base.degradesOnReduceTransparency }

    internal func animationWindows(in size: CGSize, budget: EffectBudget) -> [Range<Double>]? {
        limit.coverage.drivers.contains(.clock) ? nil : (base as? any FiniteSurfaceEffect)?.animationWindows(in: size, budget: budget)
    }

    // --- [DRAWING]

    public func passes(context: EffectContext, budget: EffectBudget) -> [EffectPass] {
        base.passes(context: context, budget: budget).map { pass in
            switch pass {
            case .inline: .inline { size in inlinePass(in: size, context: context, budget: budget) }
            case .surface(let placement, let configuration, let cadence, let pipelines, _, let encode):
                .surface(placement, configuration: configuration, cadence: cadence, pipelines: pipelines, within: limit, encode: encode)
            }
        }
    }

    public func inlinePass(in size: CGSize, context: EffectContext, budget: EffectBudget) -> InlinePass { draw(in: size, context: context, budget: budget).inline }

    private func draw(in size: CGSize, context: EffectContext, budget: EffectBudget) -> EffectDraw { base.draw(in: size, context: context, budget: budget).limited(by: limit, at: context.time) }

    // --- [ENCODING]

    public func encode(
        source: any MTLTexture, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession, into graph: inout PassGraph
    ) throws(RenderingError) { try encode(source: source, image: nil, coverage: nil, destination: destination, context: context, budget: budget, session: session, into: &graph) }

    public func encode(
        source: any MTLTexture, image: (any MTLTexture)?, coverage: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        try RenderingError.require(limit.coverage.picture == nil || coverage != nil, .requiredInput)
        try RenderingError.require(source.width == destination.width && source.height == destination.height, .matchingExtent)
        let draw = draw(in: context.size(of: destination), context: context, budget: budget)
        _ =
            switch draw.function.moves {
            case true: try draw.encode(source: source, destination: destination, context: context, into: &graph, image: image, coverage: coverage)
            case false: try encodeComposite(source: source, image: image, coverage: coverage, destination: destination, context: context, budget: budget, session: session, into: &graph)
            }
        return
    }

    private func encodeComposite(
        source: any MTLTexture, image: (any MTLTexture)?, coverage: (any MTLTexture)?, destination: any MTLTexture, context: EffectContext, budget: EffectBudget, session: ComputeEffectSession,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        let format: MTLPixelFormat = destination.pixelFormat == .rgba32Float ? .rgba32Float : .rgba16Float
        let picture = try session.resources(of: Self.self, for: (destination.width, destination.height, format), in: graph) { allocator throws(RenderingError) in
            try allocator.texture(width: destination.width, height: destination.height, pixelFormat: format, label: "Effects.Limited", usage: [.shaderRead, .shaderWrite, .renderTarget])
        }
        let working = context.withTime(context.time, destination: context.destination.stored(in: destination.pixelFormat))
        _ =
            switch image {
            case let image?: try base.encode(source: source, image: image, destination: picture, context: working, budget: budget, into: &graph)
            case nil: try base.encode(source: source, destination: picture, context: working, budget: budget, session: session, into: &graph)
            }
        try destination.validateWrite(inputs: [source, picture, coverage].compactMap(\.self), device: graph.commandQueue.device, matchingSize: false)
        let pass = EffectLibrary.pass(
            "limited_image", textures: [destination, source, coverage, picture],
            buffers: [.value(EffectFrameRecord(context, in: destination.pixelFormat, size: 0)), .value(limit.record(at: context.time))])
        try EffectLibrary.encode([pass], into: &graph, label: "Effects.Limited")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension DrawnEffect {
    public func limited(to coverage: Coverage = .whole, mix: Double = 1, blend: ShaderBlendMode = .normal, space: BlendingSpace = .display()) -> Limited<Self> {
        Limited(base: self, limit: EffectLimit(coverage: coverage, mix: mix, blend: blend, space: space))
    }
}

extension MTLPixelFormat {
    internal var defaultCoverageChannel: TextureChannel {
        switch self {
        case .r8Unorm, .r8Unorm_srgb, .r8Snorm, .r16Unorm, .r16Snorm, .r16Float, .r32Float, .rg8Unorm, .rg8Unorm_srgb, .rg8Snorm, .rg16Unorm, .rg16Snorm, .rg16Float, .rg32Float: .red
        default: .alpha
        }
    }
}
