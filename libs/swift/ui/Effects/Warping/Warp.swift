internal import Algorithms
internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
public import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public protocol WarpStep: DrawnEffect {
    var share: Varying { get }
    var border: Warp.Border { get }
    var edges: Warp.Edges { get }

    func maps(in frame: EffectFrame) -> [WarpMap]
    func laid(over source: any MTLTexture, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> any WarpStep
}

public struct Warp: DrawnEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Edges: Hashable, Sendable {
        public static let mirrored = Self()
        public static let clamped = Self(across: .clamp, down: .clamp)

        public var across: metal_wrap_mode_code = .mirror
        public var down: metal_wrap_mode_code = .mirror
        public var feather: Double = 0
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Border: Hashable, Sendable {
        public static let open = Self()
        public static let empty = Self(across: .black, down: .black)

        public var across: warp_edge = .open
        public var down: warp_edge = .open
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Fringe: Hashable, Sendable {
        public static let none = Self()

        public var amount: Float = 0
        public var power: Float = 2
        public var axis: UnitPoint = .center
        public var dispersion: Float = 0
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Exposure: Equatable, Sendable {
        public static let instant = Self(moments: 1)

        public var shutter: imaging_shutter = .init()
        public var moments: Int = 5
    }

    public enum Content: String, Codable, CaseIterable, Sendable {
        case light
        case numbers
    }

    public var steps: [any WarpStep]
    public var share: Varying
    public var edges: Edges?
    public var fringe: Fringe
    public var exposure: Exposure
    public var sides: warp_sides
    public var sampling: metal_sampling_code
    public var taps: UInt32
    public var content: Content

    public init(
        share: Varying = 1, edges: Edges? = nil, fringe: Fringe = .none, exposure: Exposure = .instant, sides: warp_sides = .both, sampling: metal_sampling_code = .cubic, taps: UInt32 = 64,
        content: Content = .light, @ListBuilder<any WarpStep> _ steps: () -> [any WarpStep]
    ) {
        self.steps = steps()
        (self.share, self.edges, self.fringe, self.exposure) = (share, edges, fringe, exposure)
        (self.sides, self.sampling, self.taps, self.content) = (sides, sampling, taps, content)
    }

    public var drivers: EffectDriver { EffectDriver(steps.lazy.flatMap { step in [step.drivers, step.share.drivers] }).union(share.drivers) }

    private func moments(in frame: EffectFrame, of sampling: Warp_sampling) -> [[(step: any WarpStep, map: WarpMap)]] {
        (0..<sampling.moments).map { index in
            let moment = frame.at(frame.context.time + Double(imaging_warp_moment(sampling, index)))
            return Array(steps.flatMap { step in step.maps(in: moment).map { map in (step: step, map: map) } }.reversed())
        }
    }

    private func sampled(in frame: EffectFrame) -> Warp_sampling {
        let edges = edges ?? steps.first?.edges ?? .mirrored
        let moments = exposure.shutter.seconds > 0 || exposure.shutter.readout != .zero ? min(max(1, exposure.moments), Int(warp_most_moments)) : 1
        return Warp_sampling(
            softened: .init(handle: 0), sampling: sampling, reach: 3, softness: 0, overshoot: 0.75, across: edges.across, down: edges.down, share: 1, fields: 0, feather: Float(edges.feather),
            dispersion: fringe.dispersion, axis: fringe.axis.vector, fringe: fringe.amount, fringe_power: fringe.power, sides: sides, taps: taps, shutter: exposure.shutter,
            moments: UInt32(moments), frames: 1, interval: 0, time: Float(frame.context.time), origin: .init(), whole: .init(), region: .init())
    }

    private func reach(of sampling: Warp_sampling, over moments: AuthoredRecord, extent: SIMD2<Float>) -> SIMD2<Float> {
        let whole = Warp_box(low: .zero, high: extent)
        var chains = moments.bytes
        chains.count = RecordArena.aligned(chains.count)
        let farthest = withUnsafePointer(to: sampling) { sampling in
            unsafe chains.withUnsafeBytes { bytes in unsafe imaging_warp_reach(sampling, bytes.baseAddress.unsafelyUnwrapped, bytes.count, extent, whole).farthest }
        }
        return simd_min(farthest, extent)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw { drawn(in: frame) }

    private func drawn(in frame: EffectFrame, holding held: [FieldPicture: any MTLTexture]? = nil) -> EffectDraw {
        let extent = frame.bounds.size.extent
        var sampling = sampled(in: frame)
        sampling.share = Float(share.value)
        let moments = moments(in: frame, of: sampling)
        let maps = Array(moments.joined())
        let shown = held == nil ? maps.map { entry in entry.map.picture }.shared : (picture: nil, refusal: nil)
        let fits = moments.allSatisfy { maps in maps.count <= Int(warp_most_maps) } && maps.allSatisfy { entry in entry.map.rows <= Int(warp_most_rows) }
        let chains = moments.map { maps in AuthoredRecord.step(maps.map { entry in entry.map.step(share: entry.step.share, border: entry.step.border, holding: held ?? [:]) }) }
        let joined = chains.dropFirst().reduce(chains[0]) { chain, next in chain.followed(by: next) }
        let record = AuthoredRecord(effect_warp(sampling: sampling, numbers: content == .numbers ? 1 : 0, reserved: 0), share.members(at: \.sampling.share, reach: .element))
        return maps.isEmpty
            ? .unchanged
            : EffectDraw(
                authored: record.followed(by: joined), picture: shown.picture, reach: CGSize(reach(of: sampling, over: joined, extent: extent)), reads: held.map { held in Array(held.values) } ?? [],
                needsTextures: maps.contains { entry in entry.map.needsTexture }, refusal: maps.firstNonNil { entry in entry.map.refusal } ?? (fits ? shown.refusal : .textureInputs))
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { draw(in: frame).refusals + steps.flatMap { step in step.maps(in: frame).flatMap(\.refusals) + ((step as? UnreadEffect)?.refusals(in: frame) ?? []) } }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        var laid = self
        laid.steps = try steps.enumerated().map { index, step throws(RenderingError) in try step.laid(over: source, session: textures.session.instance(index), into: &graph) }
        let pictures = Set(laid.steps.flatMap { step in step.maps(in: frame) }.compactMap(\.picture))
        let held = try pictures.map { picture throws(RenderingError) in (picture, try graph.texture(of: picture, over: textures, in: frame)) }
        try laid.drawn(in: frame, holding: Dictionary(uniqueKeysWithValues: held).compactMapValues(\.self)).encode(textures, in: frame, into: &graph)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.share == rhs.share && (lhs.edges, lhs.fringe, lhs.exposure) == (rhs.edges, rhs.fringe, rhs.exposure)
            && (lhs.sides, lhs.sampling, lhs.taps, lhs.content) == (rhs.sides, rhs.sampling, rhs.taps, rhs.content) && lhs.steps.elementsEqual(rhs.steps) { lhs, rhs in lhs.matches(rhs) }
    }
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension Warp: Codable {
    private enum CodingKeys: CodingKey { case steps, share, edges, fringe, exposure, sides, sampling, taps, content }

    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts, plain) = (try decoder.container(keyedBy: CodingKeys.self), DesignParts.of(decoder.userInfo), Self {})
        let steps: [JSONValue] = try stated.decode(forKey: .steps)
        self.init(
            share: try stated.decode(forKey: .share, default: plain.share), edges: try stated.decode(forKey: .edges), fringe: try stated.decode(forKey: .fringe, default: plain.fringe),
            exposure: try stated.decode(forKey: .exposure, default: plain.exposure), sides: try stated.decode(forKey: .sides, default: plain.sides),
            sampling: try stated.decode(forKey: .sampling, default: plain.sampling), taps: try stated.decode(forKey: .taps, default: plain.taps),
            content: try stated.decode(forKey: .content, default: plain.content)
        ) { steps.map { step in step.warpStep(by: parts) } }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.of(encoder.userInfo)
        var stated = encoder.container(keyedBy: CodingKeys.self)
        try stated.encode(steps.map { step throws(RenderingError) in try step.statement(by: parts) }, forKey: .steps)
        try stated.encode(share, forKey: .share)
        try stated.encodeIfPresent(edges, forKey: .edges)
        try stated.encode(fringe, forKey: .fringe)
        try stated.encode(exposure, forKey: .exposure)
        try stated.encode(sides, forKey: .sides)
        try stated.encode(sampling, forKey: .sampling)
        try stated.encode(taps, forKey: .taps)
        try stated.encode(content, forKey: .content)
    }
}

extension JSONValue {
    fileprivate func warpStep(by parts: DesignParts) -> any WarpStep {
        let effect = effect(by: parts)
        return effect as? any WarpStep
            ?? UnreadEffect(self, for: .refused(.init(.unfit, at: self["effect"]?.text, stating: "\(self["effect"]?.text ?? "Nothing") moves no place of a picture, so a warp takes no step from it")))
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

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { Warp { self }.refusals(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try Warp { self }.encode(textures, in: frame, into: &graph) }
}

extension CGSize {
    internal var extent: SIMD2<Float> { SIMD2(Float(width), Float(height)) }

    internal init(_ extent: SIMD2<Float>) { self.init(width: CGFloat(extent.x), height: CGFloat(extent.y)) }
}

extension UnitPoint { internal var vector: SIMD2<Float> { SIMD2(Float(x), Float(y)) } }
