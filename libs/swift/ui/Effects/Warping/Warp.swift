public import CoreGraphics
internal import EffectsLayout
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum WarpFunction: String, EffectFunction {
    case warp = "effect_warp"
    case ripples = "effect_ripples"
    case sorted = "Spans_parameters"
    case emboss = "effect_emboss"

    var name: String { "\(rawValue)_view" }
    var textureName: String? { rawValue }
    var usage: Shader.UsageType { .layerEffect }
    var moves: Bool { self != .emboss }
}

public protocol WarpStep: DrawnEffect {
    var edges: Warp.Edges { get }

    func maps(in frame: EffectFrame) -> [WarpMap]
}

public struct Warp: DrawnEffect {
    @MemberwiseInit(.public) public struct Edges: Hashable, Sendable {
        public static let mirrored = Self()
        public static let clamped = Self(across: .clamp, down: .clamp)

        public var across: metal_wrap_mode_code = .mirror
        public var down: metal_wrap_mode_code = .mirror
        public var feather: Double = 0
    }

    @MemberwiseInit(.public) public struct Fringe: Hashable, Sendable {
        public static let none = Self()

        public var amount: Float = 0
        public var power: Float = 2
        public var axis: UnitPoint = .center
        public var dispersion: Float = 0
    }

    @MemberwiseInit(.public) public struct Exposure: Hashable, Sendable {
        public static let instant = Self()

        public var duration: Double = 0
        public var moments: Int = 1

        fileprivate var offsets: [Double] {
            let count = duration > 0 ? min(max(1, moments), Int(warp_most_moments)) : 1
            return (0..<count).map { index in duration * ((Double(index) + 0.5) / Double(count) - 0.5) }
        }
    }

    public var steps: [any WarpStep]
    public var share: Varying
    public var edges: Edges?
    public var fringe: Fringe
    public var exposure: Exposure
    public var sides: Warp_sides
    public var sampling: metal_sampling_code
    public var taps: UInt32

    public init(
        share: Varying = 1, edges: Edges? = nil, fringe: Fringe = .none, exposure: Exposure = .instant, sides: Warp_sides = .both, sampling: metal_sampling_code = .cubic, taps: UInt32 = 64,
        @ListBuilder<any WarpStep> _ steps: () -> [any WarpStep]
    ) {
        self.steps = steps()
        (self.share, self.edges, self.fringe, self.exposure) = (share, edges, fringe, exposure)
        (self.sides, self.sampling, self.taps) = (sides, sampling, taps)
    }

    public var drivers: EffectDriver { EffectDriver(steps.lazy.map(\.drivers)).union(share.follows?.drivers ?? []) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let extent = frame.bounds.size.extent
        let moments = exposure.offsets.map { offset in
            let moment = frame.with(context: frame.context.withTime(frame.context.time + offset))
            return Array(steps.flatMap { step in step.maps(in: moment) }.reversed())
        }
        let edges = edges ?? steps.first?.edges ?? .mirrored
        let sampling = Warp_sampling(
            share: .whole, softened: .init(handle: 0), sampling: sampling, reach: 1, across: edges.across, down: edges.down, feather: Float(edges.feather), dispersion: fringe.dispersion,
            axis: fringe.axis.vector, fringe: fringe.amount, fringe_power: fringe.power, motion_across: .zero, motion_down: .zero, sides: sides, taps: taps, moments: UInt32(moments.count), frames: 0,
            interval: 0, absent: 0)
        let payload = moments.reduce(into: Data()) { payload, maps in
            payload.append(Data(step: Warp_moment(weight: 1, reserved: (0, 0, 0)), payload: maps.reduce(into: Data()) { steps, map in steps.append(map.step) }))
        }
        let moved = moments.reduce(SIMD2<Float>.zero) { widest, maps in simd_max(widest, maps.reduce(.zero) { sum, map in sum + map.reach }) }
        let parted = abs(fringe.amount) * pow(simd_length(extent) / extent.min(), fringe.power) * 0.5 * extent
        let support: Float =
            switch sampling.sampling {
            case .nearest: 0
            case .linear: 0.5
            case .cubic: 2
            case .lanczos: Float(sampling.reach)
            }
        let footprint = support * Float(frame.context.pixelLength)
        let images = [share.modulation?.picture(in: frame.bounds.size)?.image] + moments.flatMap { maps in maps.map(\.image) }
        let fits = moments.allSatisfy { maps in maps.count <= Int(warp_most_maps) }
        return moments.allSatisfy(\.isEmpty)
            ? .unchanged
            : EffectDraw(
                WarpFunction.warp, effect_warp(share: share.record(at: frame.context.time), sampling: sampling), payload: payload, images: images,
                reach: simd_min(Float(abs(share.value)) * (1 + abs(fringe.dispersion)) * moved + parted, extent) + footprint, inlineFailure: fits ? nil : .textureInputs)
    }

    private func fitted(in frame: EffectFrame) throws(RenderingError) -> EffectDraw {
        let count = steps.reduce(0) { count, step in count + step.maps(in: frame).count }
        try RenderingError.require(count <= Int(warp_most_maps), .capacity(count, limit: Int(warp_most_maps)))
        return draw(in: frame)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try fitted(in: frame).encode(source: textures.content(), destination: textures.destination, context: frame.context, into: &graph, image: textures.picture)
    }

    public func encode(_ textures: EffectTextures, limitedBy limit: EffectLimit, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let mask = try limit.prepare(textures.mask, over: textures.destination, context: frame.context, session: textures.session, into: &graph)
        try fitted(in: frame).encode(source: textures.content(), destination: textures.destination, context: frame.context, into: &graph, image: textures.picture, mask: mask)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.share == rhs.share && (lhs.edges, lhs.fringe, lhs.exposure) == (rhs.edges, rhs.fringe, rhs.exposure) && (lhs.sides, lhs.sampling, lhs.taps) == (rhs.sides, rhs.sampling, rhs.taps)
            && lhs.steps.elementsEqual(rhs.steps) { lhs, rhs in lhs.matches(rhs) }
    }
}

// --- [MAPS]

public protocol WarpRecord: BitwiseCopyable {
    static var kind: Warp_map_code { get }
    var map: Warp_map { get set }
}

public protocol WarpRow: BitwiseCopyable { static var kind: Warp_map_code { get } }

public struct WarpMap: Sendable {
    public enum Plane: Sendable {
        case rows([SIMD4<Float>], width: Int)
        case image(Image)
        case light(texel: CGFloat)
        case coverage(Coverage, texel: CGFloat)
    }

    fileprivate let step: Data
    fileprivate let reach: SIMD2<Float>
    fileprivate let image: Image?

    private init(_ record: some BitwiseCopyable, payload: Data, image: Image? = nil, reach stated: SIMD2<Float>?, in frame: EffectFrame) {
        let extent = frame.bounds.size.extent
        let bound = withUnsafeBytes(of: record) { map in
            payload.withUnsafeBytes { rows in unsafe warp_map_reach(map.assumingMemoryBound(to: Warp_map.self).baseAddress, rows.baseAddress, extent) }
        }
        (step, reach, self.image) = (Data(step: record, payload: payload), stated ?? bound, image)
    }

    public init<Record: WarpRecord>(_ record: Record, share: Float = 1, in frame: EffectFrame) {
        var stated = record
        stated.map = Warp_map(share: .init(coverage: .init(handle: 0), value: share, least: 1), kind: Record.kind, reserved: 0)
        self.init(stated, payload: Data(), reach: nil, in: frame)
    }

    public init<Row: WarpRow>(_ rows: some BidirectionalCollection<Row>, share: Float = 1, in frame: EffectFrame) {
        let held = Array(rows.suffix(Int(warp_most_rows)))
        let map = Warp_map(share: .init(coverage: .init(handle: 0), value: share, least: 1), kind: Row.kind, reserved: 0)
        self.init(Warp_rows(map: map, count: UInt32(held.count), reserved: 0), payload: Data(elements: held), reach: nil, in: frame)
    }

    public init(_ plane: Plane, reading: Warp_reading, gain: metal_packed_float4x4 = .identity, share: Float = 1, reach: SIMD2<Float>? = nil, in frame: EffectFrame) {
        let extent = frame.bounds.size.extent
        func grid(_ texel: CGFloat, _ source: effect_plane_source) -> effect_plane {
            let count = simd_max(.one, (extent / Float(max(texel, frame.context.pixelLength))).rounded(.up))
            return effect_plane(width: UInt32(count.x), height: UInt32(count.y), source: source, reserved: 0)
        }
        let (payload, image): (Data, Image?) =
            switch plane {
            case .rows(let texels, let width):
                (Data(padded: effect_plane(width: UInt32(width), height: UInt32(texels.count / max(1, width)), source: .rows, reserved: 0), payload: Data(elements: texels)), nil)
            case .image(let image): (Data(padded: effect_plane(width: 0, height: 0, source: .image, reserved: 0)), image)
            case .light(let texel): (Data(padded: grid(texel, .light)), nil)
            case .coverage(let coverage, let texel):
                (Data(padded: grid(texel, .coverage), payload: Data(elements: [coverage.record(at: frame.context.time)])), coverage.picture(in: frame.bounds.size)?.image)
            }
        let map = Warp_map(share: .init(coverage: .init(handle: 0), value: share, least: 1), kind: .picture, reserved: 0)
        self.init(
            Warp_picture(map: map, plane: .init(handle: 0), gain: gain, reading: reading, sampling: .linear, reach: 1, carried: 0), payload: payload, image: image, reach: reach, in: frame)
    }
}

extension Warp_homography: WarpRecord { public static var kind: Warp_map_code { .homography } }
extension Warp_lens: WarpRecord { public static var kind: Warp_map_code { .lens } }
extension Warp_polar: WarpRecord { public static var kind: Warp_map_code { .polar } }
extension Warp_waves: WarpRecord { public static var kind: Warp_map_code { .waves } }
extension Warp_turbulence: WarpRecord { public static var kind: Warp_map_code { .turbulence } }
extension Warp_edges: WarpRecord { public static var kind: Warp_map_code { .edges } }
extension Warp_ripple: WarpRow { public static var kind: Warp_map_code { .ripples } }
extension Warp_pole: WarpRow { public static var kind: Warp_map_code { .poles } }
extension Warp_stroke: WarpRow { public static var kind: Warp_map_code { .strokes } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WarpStep {
    public var edges: Warp.Edges { .mirrored }

    fileprivate func matches(_ other: any WarpStep) -> Bool { self == other as? Self }

    public func draw(in frame: EffectFrame) -> EffectDraw { Warp { self }.draw(in: frame) }
}

extension EffectDraw {
    internal init(_ function: WarpFunction, _ record: some BitwiseCopyable, payload: Data = Data(), images: [Image?] = [], reach: SIMD2<Float>, inlineFailure: InlinePass.Requirement? = nil) {
        self.init(function, record, payload: payload, images: images, reach: CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y)), inlineFailure: inlineFailure)
    }
}

extension CGSize { internal var extent: SIMD2<Float> { SIMD2(Float(width), Float(height)) } }

extension UnitPoint { internal var vector: SIMD2<Float> { SIMD2(Float(x), Float(y)) } }

extension metal_varying_parameters { fileprivate static var whole: Self { Self(coverage: .init(handle: 0), value: 1, least: 1) } }

extension metal_packed_float4x4 {
    public static var identity: Self { Self(rows: (SIMD4(1, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(0, 0, 0, 1))) }

    internal init(_ matrix: simd_float3x3) {
        let (x, y, z) = matrix.columns
        self.init(rows: (SIMD4(x.x, x.y, 0, x.z), SIMD4(y.x, y.y, 0, y.z), SIMD4(0, 0, 1, 0), SIMD4(z.x, z.y, 0, z.z)))
    }
}
