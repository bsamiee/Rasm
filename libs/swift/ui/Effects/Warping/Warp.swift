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
    func laid(after earlier: Warp, over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any WarpStep
}

public struct Warp: DrawnEffect {
    @DefaultedCodable @MemberwiseInit(.public) public struct Edges: Hashable, Sendable {
        public static let mirrored = Self()
        public static let clamped = Self(across: .clamp, down: .clamp)

        public var across: shading_texture_wrap = .mirror
        public var down: shading_texture_wrap = .mirror
        public var feather: Double = 0
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Border: Hashable, Sendable {
        public static let open = Self()
        public static let empty = Self(across: .black, down: .black)

        public var across: imaging_warp_edge = .open
        public var down: imaging_warp_edge = .open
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

    internal struct Laid: UnkeptEffect, WarpStep {
        let map: WarpMap
        let share: Varying

        func maps(in _: EffectFrame) -> [WarpMap] { [map] }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.map.picture == rhs.map.picture && lhs.share == rhs.share }
    }

    public var steps: [any WarpStep]
    public var share: Varying
    public var edges: Edges?
    public var fringe: Fringe
    public var exposure: Exposure
    public var sides: imaging_warp_sides
    public var sampling: shading_texture_filter
    public var taps: UInt32
    public var content: Content

    public init(
        share: Varying = 1, edges: Edges? = nil, fringe: Fringe = .none, exposure: Exposure = .instant, sides: imaging_warp_sides = .both, sampling: shading_texture_filter = .cubic, taps: UInt32 = 64,
        content: Content = .light, @ListBuilder<any WarpStep> _ steps: () -> [any WarpStep]
    ) {
        self.steps = steps()
        (self.share, self.edges, self.fringe, self.exposure) = (share, edges, fringe, exposure)
        (self.sides, self.sampling, self.taps, self.content) = (sides, sampling, taps, content)
    }

    public var drivers: EffectDriver { EffectDriver(steps.lazy.flatMap { step in [step.drivers, step.share.drivers] }).union(share.drivers) }

    private func moments(in frame: EffectFrame, of sampling: imaging_warp_sampling) -> [[(step: any WarpStep, map: WarpMap)]] {
        (0..<sampling.moments).map { index in
            let moment = frame.at(frame.context.time + Double(imaging_warp_moment(sampling, index)))
            return Array(steps.flatMap { step in step.maps(in: moment).map { map in (step: step, map: map) } }.reversed())
        }
    }

    private func sampled(in frame: EffectFrame) -> imaging_warp_sampling {
        let edges = edges ?? steps.first?.edges ?? .mirrored
        let moments = exposure.shutter.seconds > 0 || exposure.shutter.readout != .zero ? imaging_warp_sampling.held(Double(exposure.moments), at: \.moments) : 1
        return imaging_warp_sampling(
            softened: .init(handle: 0), sampling: sampling, reach: 3, softness: 0, overshoot: 0.75, across: edges.across, down: edges.down, share: 1, fields: 0, feather: Float(edges.feather),
            dispersion: fringe.dispersion, axis: fringe.axis.vector, fringe: fringe.amount, fringe_power: fringe.power, sides: sides, taps: taps, shutter: exposure.shutter,
            moments: UInt32(moments), frames: 1, interval: 0, time: Float(frame.context.time), origin: .init(), whole: .init(), region: .init())
    }

    private func reach(of stated: imaging_warp_sampling, moments count: Int = 1, over moments: AuthoredRecord, extent: SIMD2<Float>) -> SIMD2<Float> {
        let whole = imaging_warp_box(low: .zero, high: extent)
        var (sampling, chains) = (stated, moments.bytes)
        (sampling.moments, chains.count) = (UInt32(count), RecordArena.aligned(chains.count))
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
        let fits = moments.allSatisfy { maps in maps.count <= Int(imaging_warp_most_maps) } && maps.allSatisfy { entry in entry.map.rows <= Int(imaging_warp_most_rows) }
        func chain(_ maps: some Collection<(step: any WarpStep, map: WarpMap)>) -> AuthoredRecord {
            .step(maps.map { entry in entry.map.step(share: entry.step.share, border: entry.step.border, holding: held ?? [:]) })
        }
        let chains = moments.map { maps in chain(maps) }
        let joined = chains.dropFirst().reduce(chains[0]) { chain, next in chain.followed(by: next) }
        let measured = moments.flatMap { maps in maps.indices.filter { index in maps[index].map.measures != nil }.map { last in chain(maps[...last]) } }
        let farthest = measured.reduce(reach(of: sampling, moments: moments.count, over: joined, extent: extent)) { held, part in
            simd_max(held, reach(of: sampling, over: part, extent: extent))
        }
        let record = AuthoredRecord(effect_warp(sampling: sampling, numbers: content == .numbers ? 1 : 0, reserved: 0), share.members(at: \.sampling.share, reach: .element))
        return maps.isEmpty
            ? .unchanged
            : EffectDraw(
                authored: record.followed(by: joined), picture: shown.picture, reach: CGSize(farthest), reads: held.map { held in Array(held.values) } ?? [],
                needsTextures: maps.contains { entry in entry.map.needsTexture }, refusal: maps.firstNonNil { entry in entry.map.refusal } ?? (fits ? shown.refusal : .textureInputs))
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let stated = steps.flatMap { step -> [RenderingError.Refusal] in
            let unread: [RenderingError.Refusal] = (step as? UnreadEffect)?.refusals(in: frame) ?? []
            return step.maps(in: frame).flatMap(\.refusals) + unread
        }
        return draw(in: frame).refusals + stated + imaging_warp_sampling.refusals(of: Double(exposure.moments), at: \.moments)
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let measured = steps.flatMap { step in step.maps(in: frame).compactMap(\.measures) }.reduce(PictureWindows.Reach.none) { held, part in held + part }
        return try reach(of: draws(in: frame), in: frame) + measured
    }

    // --- [TEXTURES]

    private func laid(over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Self {
        var laid = with { warp in (warp.steps, warp.edges) = ([], edges ?? steps.first?.edges) }
        _ = try steps.enumerated().map { index, step throws(RenderingError) in
            let next = try step.laid(after: laid, over: textures.with { held in held.session = textures.session.instance(index) }, in: frame, into: &graph)
            laid.steps.append(next)
        }
        return laid
    }

    private func encodeLaid(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let pictures = Set(steps.flatMap { step in step.maps(in: frame) }.compactMap(\.picture))
        let held = try pictures.map { picture throws(RenderingError) in (picture, try graph.texture(of: picture, over: textures, in: frame)) }
        try drawn(in: frame, holding: Dictionary(uniqueKeysWithValues: held).compactMapValues(\.self)).encode(textures, in: frame, into: &graph)
    }

    internal func draft(over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let source = try textures.content()
        func warped() throws(RenderingError) -> any MTLTexture {
            let draft = try graph.effectTexture(like: source, format: source.pixelFormat.working, label: "Warp.Draft", usage: [.shaderRead, .shaderWrite, .renderTarget])
            let still = with { warp in (warp.exposure, warp.fringe) = (.instant, .none) }
            try still.encodeLaid(textures.with { held in held.destination = draft }, in: frame, into: &graph)
            return draft
        }
        return try steps.isEmpty ? source : warped()
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try laid(over: textures, in: frame, into: &graph).encodeLaid(textures, in: frame, into: &graph)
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
        let (stated, parts) = (try decoder.container(keyedBy: CodingKeys.self), DesignParts.effects(decoder.userInfo))
        let listed: [any WarpStep] = try stated.decode([JSONValue].self, forKey: .steps).map { step in
            step.effect(by: parts, else: "moves no place of a picture, so a warp takes no step from it") { unread in unread }
        }
        self.init { listed }
        share = try stated.decode(forKey: .share, default: share)
        edges = try stated.decodeIfPresent(Edges.self, forKey: .edges)
        fringe = try stated.decode(forKey: .fringe, default: fringe)
        exposure = try stated.decode(forKey: .exposure, default: exposure)
        sides = try stated.decode(forKey: .sides, default: sides)
        sampling = try stated.decode(forKey: .sampling, default: sampling)
        taps = try stated.decode(forKey: .taps, default: taps)
        content = try stated.decode(forKey: .content, default: content)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.effects(encoder.userInfo)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WarpStep {
    public var share: Varying { 1 }
    public var border: Warp.Border { .open }
    public var edges: Warp.Edges { .mirrored }

    fileprivate func matches(_ other: any WarpStep) -> Bool { self == other as? Self }

    public func laid(after _: Warp, over _: EffectTextures, in _: EffectFrame, into _: inout PassGraph) throws(RenderingError) -> any WarpStep { self }

    public func draw(in frame: EffectFrame) -> EffectDraw { Warp { self }.draw(in: frame) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { Warp { self }.refusals(in: frame) }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try Warp { self }.reach(in: frame) }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try Warp { self }.encode(textures, in: frame, into: &graph) }
}

extension CGSize {
    internal var extent: SIMD2<Float> { SIMD2(Float(width), Float(height)) }

    internal init(_ extent: SIMD2<Float>) { self.init(width: CGFloat(extent.x), height: CGFloat(extent.y)) }
}

extension UnitPoint { internal var vector: SIMD2<Float> { SIMD2(Float(x), Float(y)) } }
