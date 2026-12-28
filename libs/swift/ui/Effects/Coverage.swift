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
    case shown = "field_shown"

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

        fileprivate var placed: picture_fit {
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
        internal let content: @Sendable (inout GraphicsContext, CGSize) -> Void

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

    public func draw(in frame: EffectFrame) -> EffectDraw { EffectDraw(showing: amount(in: frame)) }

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
            try EffectDraw(CoverageFunction.coverage, coverage).encode(
                source: source, destination: field, in: EffectFrame(covering: field, context: working), into: &graph, image: input.map { picture in .texture(picture) })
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FIELDS]

extension Coverage {
    internal func amount(in frame: EffectFrame, drawn: EffectAmount? = nil) -> EffectAmount {
        let size = frame.bounds.size.extent
        let side = max(size.min(), 1e-4)
        let place = { (center: UnitPoint) in field_placement(basis: .site, origin: .init(x: Float(center.x) * size.x, y: Float(center.y) * size.y, z: 0), turn: .init()) }
        switch (self, drawn) {
        case (.inverse(let coverage), _): return coverage.amount(in: frame, drawn: drawn).scaled(from: 1, to: 0)
        case (_, let drawn?): return drawn
        case (.constant(let share), nil): return .even(Double(min(max(share, 0), 1)))
        case (.linear(let start, let end), nil):
            let ramp = Field.ramp(from: SIMD3(Float(start.x), Float(start.y), 0), to: SIMD3(Float(end.x), Float(end.y), 0))
            return start == end ? .even(0) : .following(Following(ramp, lane: .y))
        case (.focal(let center, let extent, let aspect, let feather, let power), nil):
            let (radius, across) = (Float(max(extent, 0)) * side, Float(max(aspect, 0)))
            let isRound = radius > 0 && across > 0
            let half = SIMD2(isRound ? radius / across : size.sum() + radius, radius)
            let outline = metal_field_instruction_parameters(operation: isRound ? .ellipse : .box, frame: .identity, first: SIMD4(half.x, half.y, isRound ? 2 : 0, 0), second: .zero)
            let shape = Field.shape([field_figure(shape: outline, carried: 0)], at: place(center))
            return .following(Following(shape, at: Self.knots(from: 0, to: Float(max(feather, 0)) * side) { share in pow(share, Float(max(1, power))) }))
        case (.roundedRectangle(let center, let halfExtent, let radius, let feather), nil):
            let half = SIMD2(Float(max(halfExtent.width, 0)), Float(max(halfExtent.height, 0))) * size
            let outline = metal_field_instruction_parameters.roundedBox(half: half, corner: min(Float(max(radius, 0)) * side / max(half.min(), .leastNormalMagnitude), 1))
            let edge = 0.5 * Float(max(feather, 0)) * side
            let shape = Field.shape([field_figure(shape: outline, carried: 0)], at: place(center))
            return .following(Following(shape, at: Self.knots(from: -edge, to: edge) { share in 1 - share.eased }))
        case (.clouds(let scale, let octaves, let drift, let seed), nil):
            let wavelength = Float(max(scale, 0.01)) * side
            let domain = field_noise_domain(
                place: place(.center), wavelength: .init(x: wavelength, y: wavelength, z: 0), drift: .init(x: Float(drift.dx) * side, y: Float(drift.dy) * side, z: 0), evolution: 0, period: 0,
                clock: 0, seed: metal_seed_parameters(seed: Int32(bitPattern: seed), draw: 0, stream: Self.self), distortion: 0, stages: 0)
            let waves = metal_octaves_parameters(detail: Float(min(max(octaves, 1), 8) - 1), roughness: 0.5, lacunarity: 2, damping: 0, advection: 0, turn: 0)
            let noise = Field(field_noise(domain: domain, octaves: waves, law: metal_perlin_parameters(fractal: .fbm, offset: 0, gain: 0)))
            return .following(Following(noise, at: Self.knots(from: -0.16, to: 0.16, \.eased)))
        case (.clusters(let spacing, let size, let share, let seed), nil):
            let cell = Double(max(spacing, 0.02))
            let points = Double(side)
            let spots = Scatter(
                spacing: cell * points, size: Varying(min(max(Double(size), 0), 0.5 * cell) * points), density: Varying(Double(share)), seed: seed, sizes: .power(exponent: 2, within: 1...2))
            let elements = spots.record(at: 0, stream: Self.self).elements
            return .following(Following(Field(field_scatter(elements: elements, place: place(.center), clock: 0, drift: .zero, softness: 1, reading: .covered))))
        case (.light(let range, let softness), nil):
            let fade = max(softness, 1e-4)
            let (low, high) = (range.lowerBound > 0 ? range.lowerBound : -.infinity, range.upperBound < 1 ? range.upperBound : .infinity)
            let levels = (Self.knots(from: low - fade, to: low, \.self) + Self.knots(from: high, to: high + fade, \.self)).map(\.at).filter(\.isFinite)
            let knots = levels.sorted().map { level in FieldResponse.Knot(level.linearized, (1 + (level - low) / fade).eased * (1 + (high - level) / fade).eased) }
            return knots.isEmpty ? .even(1) : .following(Following(.picture(.content, sampling: .nearest), at: knots, lane: .luminance))
        case (.image(let image, let fit), nil): return .following(Following(Self.laid(.made(DrawnPicture(image)), fit: fit, lane: 3)))
        case (.drawing(let drawing), nil): return .following(Following(Self.laid(.made(DrawnPicture(drawing)), fit: .stretch, lane: 3)))
        }
    }

    fileprivate static func laid(_ picture: FieldPicture, fit: ImageFit, lane: Int, past: metal_wrap_mode_code? = nil) -> Field {
        let side = past ?? (fit == .contain ? .transparentBlack : .clamp)
        return .picture(picture, fit: fit.placed, across: side, down: side, lanes: lane..<(lane + 1))
    }

    fileprivate static func knots(from start: Float, to end: Float, _ value: (Float) -> Float) -> [FieldResponse.Knot] {
        let steps = end > start ? 8 : 1
        return (0...steps).map { step in
            let share = Float(step) / Float(steps)
            return FieldResponse.Knot(start + (end - start) * share, value(share))
        }
    }
}

extension Varying {
    internal func amount(in frame: EffectFrame, drawn: EffectAmount? = nil) -> EffectAmount {
        let whole = value.isFinite ? value : 0
        let held = least.isFinite ? min(max(least, -1), 1) : 0
        return switch follows {
        case let coverage? where whole != 0 && held < 1: coverage.amount(in: frame, drawn: drawn).scaled(from: whole * held, to: whole)
        case .some, nil: .even(whole)
        }
    }
}

extension Float {
    fileprivate var eased: Self {
        let share = Swift.min(Swift.max(self, 0), 1)
        return share * share * (3 - 2 * share)
    }

    fileprivate var linearized: Self { self <= 0.04045 ? self / 12.92 : pow((self + 0.055) / 1.055, 2.4) }
}

// --- [RASTERS]

extension Coverage.Raster {
    fileprivate var isWhole: Bool { pixelExtent == CGRect(x: 0, y: 0, width: texture.width, height: texture.height) }

    private var picture: FieldPicture {
        var picture = FieldPicture.texture(texture)
        picture.region = isWhole ? nil : pixelExtent
        return picture
    }

    internal func amount(for coverage: Coverage?) throws(RenderingError) -> EffectAmount {
        let edge = try 0.5 * record().feather
        let field = Coverage.laid(picture, fit: coverage?.pictureFit ?? fit, lane: Int(channel.rawValue), past: edge > 0 ? .clamp : nil)
        return .following(Following(field, at: edge > 0 ? Coverage.knots(from: -edge, to: edge) { share in 1 - share.eased } : []))
    }

    internal func whole(in context: EffectContext, into graph: inout PassGraph) throws(RenderingError) -> Self {
        switch isWhole {
        case true: return self
        case false:
            _ = try record()
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: texture.pixelFormat.working, width: Int(pixelExtent.width), height: Int(pixelExtent.height), mipmapped: false)
            (descriptor.usage, descriptor.storageMode) = ([.shaderRead, .shaderWrite], .private)
            let part = try graph.texture(descriptor, label: "Effects.Raster")
            let encoding = context.destination.stored(in: part.pixelFormat).displayEncoding
            try EffectDraw(PictureFunction.picture, effect_image(encoding: encoding)).encode(
                source: nil, destination: part, in: EffectFrame(covering: part, context: context), into: &graph, image: picture)
            return Self(part, fit: fit, channel: channel, values: values)
        }
    }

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

    internal var working: Self {
        switch self {
        case .r32Float, .rg32Float, .rgba32Float: .rgba32Float
        default: .rgba16Float
        }
    }

    internal var defaultCoverageChannel: shader_texture_channel {
        switch self {
        case .r8Unorm, .r8Unorm_srgb, .r8Snorm, .r16Unorm, .r16Snorm, .r16Float, .r32Float, .rg8Unorm, .rg8Unorm_srgb, .rg8Snorm, .rg16Unorm, .rg16Snorm, .rg16Float, .rg32Float: .red
        default: .alpha
        }
    }
}
