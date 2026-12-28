public import CoreGraphics
internal import EffectsLayout
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

internal enum WarpFunction: String, EffectFunction {
    case warp = "effect_warp"
    case ripples = "effect_ripples"
    case sorted = "effect_sort"
    case emboss = "effect_emboss"

    var name: String { "\(rawValue)_view" }
    var textureName: String? { rawValue }
    var usage: Shader.UsageType { .layerEffect }
}

public protocol WarpStep: DrawnEffect {
    var share: Varying { get }
    var border: Warp.Border { get }
    var edges: Warp.Edges { get }

    func maps(in frame: EffectFrame) -> [WarpMap]
    func laid(over source: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> any WarpStep
}

public struct Warp: DrawnEffect {
    @MemberwiseInit(.public) public struct Edges: Hashable, Sendable {
        public static let mirrored = Self()
        public static let clamped = Self(across: .clamp, down: .clamp)

        public var across: metal_wrap_mode_code = .mirror
        public var down: metal_wrap_mode_code = .mirror
        public var feather: Double = 0
    }

    @MemberwiseInit(.public) public struct Border: Hashable, Sendable {
        public static let open = Self()
        public static let empty = Self(across: .black, down: .black)

        public var across: Warp_edge = .open
        public var down: Warp_edge = .open
    }

    @MemberwiseInit(.public) public struct Fringe: Hashable, Sendable {
        public static let none = Self()

        public var amount: Float = 0
        public var power: Float = 2
        public var axis: UnitPoint = .center
        public var dispersion: Float = 0
    }

    @MemberwiseInit(.public) public struct Exposure: Equatable, Sendable {
        public static let instant = Self(moments: 1)

        public var shutter: imaging_shutter = .init()
        public var moments: Int = 5

        public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs.shutter, rhs.shutter) && lhs.moments == rhs.moments }
    }

    public enum Content: CaseIterable, Sendable {
        case light
        case numbers
    }

    public var steps: [any WarpStep]
    public var share: Varying
    public var edges: Edges?
    public var fringe: Fringe
    public var exposure: Exposure
    public var sides: Warp_sides
    public var sampling: metal_sampling_code
    public var taps: UInt32
    public var content: Content

    public init(
        share: Varying = 1, edges: Edges? = nil, fringe: Fringe = .none, exposure: Exposure = .instant, sides: Warp_sides = .both, sampling: metal_sampling_code = .cubic, taps: UInt32 = 64,
        content: Content = .light, @ListBuilder<any WarpStep> _ steps: () -> [any WarpStep]
    ) {
        self.steps = steps()
        (self.share, self.edges, self.fringe, self.exposure) = (share, edges, fringe, exposure)
        (self.sides, self.sampling, self.taps, self.content) = (sides, sampling, taps, content)
    }

    public var drivers: EffectDriver { EffectDriver(steps.lazy.flatMap { step in [step.drivers, step.share.follows?.drivers ?? []] }).union(share.follows?.drivers ?? []) }

    private func moments(in frame: EffectFrame, of sampling: Warp_sampling) -> [[(step: any WarpStep, map: WarpMap)]] {
        (0..<sampling.moments).map { index in
            let moment = frame.with(context: frame.context.withTime(frame.context.time + Double(imaging_warp_moment(sampling, index))))
            return Array(steps.flatMap { step in step.maps(in: moment).map { map in (step: step, map: map) } }.reversed())
        }
    }

    private func sampled(in frame: EffectFrame) -> Warp_sampling {
        let edges = edges ?? steps.first?.edges ?? .mirrored
        let moments = exposure.shutter.seconds > 0 || exposure.shutter.readout != .zero ? min(max(1, exposure.moments), Int(warp_most_moments)) : 1
        return Warp_sampling(
            softened: .init(handle: 0), sampling: sampling, reach: 3, across: edges.across, down: edges.down, share: 1, fields: 0, feather: Float(edges.feather), dispersion: fringe.dispersion,
            axis: fringe.axis.vector, fringe: fringe.amount, fringe_power: fringe.power, sides: sides, taps: taps, shutter: exposure.shutter, moments: UInt32(moments), frames: 1, interval: 0,
            time: Float(frame.context.time))
    }

    private func reach(of sampling: Warp_sampling, over moments: AuthoredRecord, extent: SIMD2<Float>) -> SIMD2<Float> {
        let whole = Warp_box(low: .zero, high: extent)
        var chains = moments.bytes
        chains.count = RecordArena.aligned(chains.count)
        let farthest = withUnsafePointer(to: sampling) { sampling in
            chains.withUnsafeBytes { bytes in unsafe imaging_warp_reach(sampling, bytes.baseAddress.unsafelyUnwrapped, bytes.count, extent, whole).farthest }
        }
        return simd_min(farthest, extent)
    }

    private func drawn<Failure: Error>(in frame: EffectFrame, _ amount: (Varying) throws(Failure) -> EffectAmount) throws(Failure) -> EffectDraw {
        let extent = frame.bounds.size.extent
        var sampling = sampled(in: frame)
        let (value, following) = try amount(share).control
        sampling.share = Float(following == nil ? value : share.value)
        let moments = moments(in: frame, of: sampling)
        let maps = Array(moments.joined())
        let fits = moments.allSatisfy { maps in maps.count <= Int(warp_most_maps) } && maps.allSatisfy { entry in entry.map.rows <= Int(warp_most_rows) }
        let chains = try moments.map { maps throws(Failure) in
            AuthoredRecord.step(try maps.map { entry throws(Failure) in try entry.map.step(share: entry.step.share, border: entry.step.border, amount) })
        }
        let joined = chains.dropFirst().reduce(chains[0]) { chain, next in chain.followed(by: next) }
        let record = AuthoredRecord(
            effect_warp(sampling: sampling, numbers: content == .numbers ? 1 : 0, reserved: 0), following.map { following in [.varying(\.sampling.share, following: following.read(at: .element))] } ?? [])
        return maps.isEmpty
            ? .unchanged
            : EffectDraw(
                WarpFunction.warp, authored: record.followed(by: joined), images: maps.map { entry in entry.map.image }, reach: CGSize(reach(of: sampling, over: joined, extent: extent)),
                reads: maps.compactMap { entry in entry.map.texture }, inlineFailure: fits ? nil : .textureInputs)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw { drawn(in: frame) { share in share.amount(in: frame) } }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        var laid = self
        laid.steps = try steps.enumerated().map { index, step throws(RenderingError) in try step.laid(over: source, session: textures.session.instance(index), into: &graph) }
        let draw = try laid.drawn(in: frame) { share throws(RenderingError) in
            let picture = share.follows?.readsPicture == true ? textures.picture : nil
            return share.amount(in: frame, drawn: try picture.map { picture throws(RenderingError) in try Coverage.Raster(picture).amount(for: share.follows) })
        }
        try draw.encode(source: source, destination: textures.destination, in: frame, into: &graph, image: textures.image, limit: textures.limit)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.share == rhs.share && (lhs.edges, lhs.fringe, lhs.exposure) == (rhs.edges, rhs.fringe, rhs.exposure) && (lhs.sides, lhs.sampling, lhs.taps, lhs.content) == (rhs.sides, rhs.sampling, rhs.taps, rhs.content)
            && lhs.steps.elementsEqual(rhs.steps) { lhs, rhs in lhs.matches(rhs) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WarpStep {
    public var share: Varying { 1 }
    public var border: Warp.Border { .open }
    public var edges: Warp.Edges { .mirrored }

    fileprivate func matches(_ other: any WarpStep) -> Bool { self == other as? Self }

    public func laid(over _: any MTLTexture, session _: ComputeEffectSession, into _: inout PassGraph) throws(RenderingError) -> any WarpStep { self }

    public func draw(in frame: EffectFrame) -> EffectDraw { Warp { self }.draw(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try Warp { self }.encode(textures, in: frame, into: &graph) }
}

extension EffectDraw {
    internal init(_ function: WarpFunction, _ record: some BitwiseCopyable, payload: Data = Data(), images: [Image?] = [], reach: SIMD2<Float>, reads: [any MTLTexture] = [], inlineFailure: InlinePass.Requirement? = nil) {
        self.init(function, record, payload: payload, images: images, reach: CGSize(reach), reads: reads, inlineFailure: inlineFailure)
    }
}

extension CGSize {
    internal var extent: SIMD2<Float> { SIMD2(Float(width), Float(height)) }

    internal init(_ extent: SIMD2<Float>) { self.init(width: CGFloat(extent.x), height: CGFloat(extent.y)) }
}

extension Following {
    fileprivate func read(at reach: field_reach) -> Self {
        var copy = self
        copy.reach = reach
        return copy
    }
}

extension UnitPoint { internal var vector: SIMD2<Float> { SIMD2(Float(x), Float(y)) } }
