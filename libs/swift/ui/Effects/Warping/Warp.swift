internal import Algorithms
internal import Containers
internal import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import Foundation
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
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

extension WarpStep {
    public var drivers: EffectDriver { share.drivers }
    public var authoredColors: [EffectColor] { share.authoredColors }
    public var share: Varying { 1 }
    public var border: Warp.Border { .open }
    public var edges: Warp.Edges { .mirrored }

    public func laid(after _: Warp, over _: EffectTextures, in _: EffectFrame, into _: inout PassGraph) throws(RenderingError) -> any WarpStep { self }
    public func draw(in frame: EffectFrame) -> EffectDraw { Warp { self }.draw(in: frame) }
    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] { Warp { self }.draw(in: frame).refusals + maps(in: frame).flatMap(\.refusals) }
    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach { try Warp { self }.reach(in: frame) }
    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) { try Warp { self }.encode(textures, in: frame, into: &graph) }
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

    struct Laid: UnkeptEffect, WarpStep {
        let map: WarpMap
        let share: Varying

        func maps(in _: EffectFrame) -> [WarpMap] { [map] }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.map.picture == rhs.map.picture && lhs.share == rhs.share }
    }

    private struct Place {
        let index: Int
        let step: any WarpStep
        let frame: EffectFrame
        var map: WarpMap

        func record() throws(RenderingError) -> AuthoredRecord {
            let record = try map.step(share: step.share, border: step.border)
            try RenderingError.require(count: record.members.count, within: 0...Int(imaging_warp_most_answers), at: "steps[\(index)]", of: "values that follow a field")
            return record
        }
    }

    private struct Reading: Hashable {
        let picture: FieldPicture
        let time: Double?
    }

    static let record = String(describing: effect_warp.self)

    public var steps: [(name: String?, step: any WarpStep)]
    public var share: Varying
    public var edges: Edges?
    public var fringe: Fringe
    public var exposure: Exposure
    public var sides: imaging_warp_sides
    public var sampling: shading_texture_filter
    public var reach: Int32?
    public var softness: Float?
    public var overshoot: Float?
    public var taps: UInt32
    public var content: Content
    var numbers: [EffectNumber] = []

    public init(
        share: Varying = 1, edges: Edges? = nil, fringe: Fringe = .init(), exposure: Exposure = .instant, sides: imaging_warp_sides = .both, sampling: shading_texture_filter = .cubic,
        reach: Int32? = nil, softness: Float? = nil, overshoot: Float? = nil, taps: UInt32 = imaging_warp_sampling(.cubic).taps, content: Content = .light,
        @ListBuilder<any WarpStep> _ steps: () -> [any WarpStep]
    ) {
        self.steps = steps().map { step in (name: nil, step: step) }
        (self.share, self.edges, self.fringe, self.exposure) = (share, edges, fringe, exposure)
        (self.sides, self.sampling, self.taps, self.content) = (sides, sampling, taps, content)
        (self.reach, self.softness, self.overshoot) = (reach, softness, overshoot)
    }

    public var drivers: EffectDriver { EffectDriver(steps.map(\.step.drivers)).union(outer) }
    public var authoredColors: [EffectColor] { steps.flatMap(\.step.authoredColors) + numbers.flatMap(\.following.authoredColors) + share.authoredColors }

    private var outer: EffectDriver { EffectDriver(numbers.map(\.following.field.drivers)).union(share.drivers) }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.share == rhs.share && (lhs.edges, lhs.fringe, lhs.exposure) == (rhs.edges, rhs.fringe, rhs.exposure) && lhs.numbers == rhs.numbers
            && (lhs.sides, lhs.sampling, lhs.taps, lhs.content) == (rhs.sides, rhs.sampling, rhs.taps, rhs.content)
            && (lhs.reach, lhs.softness, lhs.overshoot) == (rhs.reach, rhs.softness, rhs.overshoot)
            && lhs.steps.elementsEqual(rhs.steps) { lhs, rhs in lhs.name == rhs.name && lhs.step.matches(rhs.step) }
    }

    // --- [SAMPLING]

    private func offsets(of sampling: imaging_warp_sampling) -> [Double] { (0..<sampling.moments).map { index in Double(imaging_warp_moment(sampling, index)) } }

    private func moments(in frame: EffectFrame, of sampling: imaging_warp_sampling) -> [[Place]] {
        offsets(of: sampling).map { offset in
            let moment = frame.at(frame.context.time + offset)
            return steps.enumerated().flatMap { index, entry in entry.step.maps(in: moment).map { map in Place(index: index, step: entry.step, frame: moment, map: map.driven(by: numbers)) } }
                .reversed()
        }
    }

    private func sampled(in frame: EffectFrame) -> imaging_warp_sampling {
        let edges = edges ?? steps.first?.step.edges ?? .mirrored
        let moments = exposure.shutter.seconds > 0 || exposure.shutter.readout != .zero ? imaging_warp_sampling.held(Double(exposure.moments), at: \.moments) : 1
        var record = imaging_warp_sampling(
            sampling, across: edges.across, down: edges.down, taps: taps, shutter: exposure.shutter, moments: UInt32(moments), time: Float(frame.context.time), reach: reach, softness: softness,
            overshoot: overshoot)
        (record.share, record.feather, record.sides) = (Float(share.value), Float(edges.feather), sides)
        (record.dispersion, record.axis, record.fringe, record.fringe_power) = (fringe.dispersion, fringe.axis.vector, fringe.amount, fringe.power)
        return record
    }

    private func reach(of stated: imaging_warp_sampling, over chains: [AuthoredRecord], extent: SIMD2<Float>) -> SIMD2<Float> {
        let whole = imaging_warp_box(low: .zero, high: extent)
        var (sampling, bytes) = (stated, chains[0].followed(by: chains.dropFirst()).bytes)
        (sampling.moments, bytes.count) = (UInt32(chains.count), RecordArena.aligned(bytes.count))
        let farthest = unsafe imaging_warp_reach(&sampling, bytes.bytes, extent, whole).farthest
        return simd_min(farthest, extent)
    }

    private func refusal(of moments: [[Place]], isHeld: Bool) -> RenderingError? {
        let places = moments.joined()
        let undrawn = numbers.first { number in number.record != Self.record && !places.contains { place in place.map.record == number.record } }
        let maps = moments.firstNonNil { places in RenderingError.Refusal.count(places.count, within: 0...Int(imaging_warp_most_maps), at: "steps", of: "maps at one moment") }
        let rows = places.firstNonNil { place in RenderingError.Refusal.count(place.map.rows, within: 0...Int(imaging_warp_most_rows), at: "steps[\(place.index)]", of: "rows") }
        let long: RenderingError? = rows.map { rows in isHeld ? .refused(rows) : .textureInputs }
        let faults: [RenderingError?] = [places.firstNonNil(\.map.refusal), undrawn?.absent, maps.map(RenderingError.refused), long]
        return faults.firstNonNil(\.self)
    }

    // --- [DRAWING]

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let sampling = sampled(in: frame)
        return drawn(moments(in: frame, of: sampling), by: sampling, in: frame, isHeld: false)
    }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let inner = steps.map { entry in entry.step.refusals(in: frame) }
        let own = draw(in: frame).refusals.filter { refusal in !inner.joined().contains(refusal) }
        let located = zip(steps.indices, inner).flatMap { index, refusals in refusals.map { refusal in refusal.within("steps[\(index)]") } }
        return own + located + imaging_warp_sampling.refusals(of: Double(exposure.moments), at: \.moments)
    }

    public func reach(in frame: EffectFrame) throws(RenderingError) -> PictureWindows.Reach {
        let sampling = sampled(in: frame)
        let moments = moments(in: frame, of: sampling)
        let reaches: [PictureWindows.Reach] = moments.map { places in places.compactMap(\.map.measures).reduce(PictureWindows.Reach.zero) { held, next in held + next } }
        let measured: PictureWindows.Reach = reaches.reduce(.zero) { held, next in held.covering(next) }
        return try reach(of: [drawn(moments, by: sampling, in: frame, isHeld: false)], in: frame) + measured
    }

    private func drawn(_ moments: [[Place]], by sampling: imaging_warp_sampling, in frame: EffectFrame, isHeld: Bool) -> EffectDraw {
        let (extent, places) = (frame.bounds.size.extent, moments.joined())
        let shared = isHeld ? nil : places.map(\.map.picture).shared
        let refusal = refusal(of: moments, isHeld: isHeld) ?? shared?.refusal
        func warped() throws(RenderingError) -> EffectDraw {
            let records = try moments.map { places throws(RenderingError) in try places.map { place throws(RenderingError) in try place.record() } }
            let chains = try records.map { rows throws(RenderingError) in try AuthoredRecord.step(rows) }
            let measured = try moments.indices.map { index throws(RenderingError) in
                let places = moments[index]
                return try places.indices.filter { last in places[last].map.measures != nil }.map { last throws(RenderingError) in
                    reach(of: sampling, over: [try .step(records[index][...last])], extent: extent)
                }
            }
            let farthest = measured.joined().reduce(reach(of: sampling, over: chains, extent: extent)) { farthest, reach in simd_max(farthest, reach) }
            let record = AuthoredRecord(effect_warp(sampling: sampling, numbers: content == .numbers ? 1 : 0, reserved: 0), share.members(at: \.sampling.share, reach: .element))
            let draw = EffectDraw(
                authored: record.followed(by: chains), picture: shared?.picture, reach: CGSize(farthest), reads: places.compactMap(\.map.held),
                needsTextures: !isHeld && places.contains(where: \.map.needsTexture))
            return numbers.filter { number in number.record == Self.record }.reduce(draw) { draw, number in draw.driven(by: number) }
        }
        return switch refusal {
        case _ where places.isEmpty: .unchanged
        case let refusal?: EffectDraw.unchanged.refused(by: refusal)
        case nil:
            switch Result(catching: warped) {
            case .success(let draw): draw
            case .failure(let error): EffectDraw.unchanged.refused(by: error)
            }
        }
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try laid(over: textures, in: frame, into: &graph).bent(textures, in: frame, into: &graph)
    }

    func draft(over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let source = try textures.content()
        func warped() throws(RenderingError) -> any MTLTexture {
            let draft = try graph.effectTexture(like: source, format: source.pixelFormat.working, label: "Warp.Draft", usage: [.shaderRead, .shaderWrite, .renderTarget])
            let still = with { warp in (warp.exposure, warp.fringe) = (.instant, .init()) }
            try still.bent(textures.with { held in held.destination = draft }, in: frame, into: &graph)
            return draft
        }
        return try steps.isEmpty ? source : warped()
    }

    private func laid(over textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> Self {
        var laid = with { warp in (warp.steps, warp.edges) = ([], edges ?? steps.first?.step.edges) }
        try steps.enumerated().forEach { index, entry throws(RenderingError) in
            let next = try entry.step.laid(after: laid, over: textures.with { held in held.session = textures.session.instance(index) }, in: frame, into: &graph)
            laid.steps.append((name: entry.name, step: next))
        }
        return laid
    }

    private func bent(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let sampling = sampled(in: frame)
        var opened: [Reading: any MTLTexture] = [:]
        func held(_ place: Place) throws(RenderingError) -> Place {
            var place = place
            place.map.held = try place.map.picture.map { picture throws(RenderingError) in
                let reading = Reading(picture: picture, time: picture.drivers.contains(.clock) ? place.frame.context.time : nil)
                switch opened[reading] {
                case let known?: return known
                case nil:
                    let texture = try graph.opened(picture, over: textures, in: place.frame)
                    opened[reading] = texture
                    return texture
                }
            }
            return place
        }
        let moments = try moments(in: frame, of: sampling).map { places throws(RenderingError) in try places.map(held) }
        try drawn(moments, by: sampling, in: frame, isHeld: true).encode(textures, in: frame, into: &graph)
    }
}

extension Warp: FiniteSurfaceEffect {
    func animationWindows(in frame: EffectFrame) -> [Range<Double>]? {
        let windows = steps.map { entry in entry.step.windows(in: frame) }
        let offsets = offsets(of: sampled(in: frame))
        let isEndless = outer.contains(.clock) || windows.contains { window in window == nil }
        let shown: [Range<Double>] = windows.compactMap(\.self).flatMap(\.self)
        return isEndless ? nil : shown.flatMap { window -> [Range<Double>] in offsets.map { offset in (window.lowerBound - offset)..<(window.upperBound - offset) } }
    }
}

extension Warp: Codable {
    private enum CodingKeys: CodingKey { case steps, share, edges, fringe, exposure, sides, sampling, reach, softness, overshoot, taps, content }

    public init(from decoder: any Decoder) throws(any Error) {
        let (stated, parts) = (try decoder.container(keyedBy: CodingKeys.self), DesignParts.effects(decoder.userInfo))
        self.init { [any WarpStep]() }
        steps = try stated.decode([JSONValue].self, forKey: .steps).map { step in
            let (name, read): (String?, any WarpStep) = step.entry(by: parts, else: "moves no place of a picture, so a warp takes no step from it") { unread in unread }
            return (name: name, step: read)
        }
        share = try stated.decode(forKey: .share, default: share)
        edges = try stated.decodeIfPresent(Edges.self, forKey: .edges)
        fringe = try stated.decode(forKey: .fringe, default: fringe)
        exposure = try stated.decode(forKey: .exposure, default: exposure)
        sides = try stated.decode(forKey: .sides, default: sides)
        sampling = try stated.decode(forKey: .sampling, default: sampling)
        reach = try stated.decodeIfPresent(Int32.self, forKey: .reach)
        softness = try stated.decodeIfPresent(Float.self, forKey: .softness)
        overshoot = try stated.decodeIfPresent(Float.self, forKey: .overshoot)
        taps = try stated.decode(forKey: .taps, default: taps)
        content = try stated.decode(forKey: .content, default: content)
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        let parts = DesignParts.effects(encoder.userInfo)
        var stated = encoder.container(keyedBy: CodingKeys.self)
        try stated.encode(steps.map { entry throws(RenderingError) in try entry.step.statement(named: entry.name, by: parts) }, forKey: .steps)
        try stated.encode(share, forKey: .share)
        try stated.encodeIfPresent(edges, forKey: .edges)
        try stated.encode(fringe, forKey: .fringe)
        try stated.encode(exposure, forKey: .exposure)
        try stated.encode(sides, forKey: .sides)
        try stated.encode(sampling, forKey: .sampling)
        try stated.encodeIfPresent(reach, forKey: .reach)
        try stated.encodeIfPresent(softness, forKey: .softness)
        try stated.encodeIfPresent(overshoot, forKey: .overshoot)
        try stated.encode(taps, forKey: .taps)
        try stated.encode(content, forKey: .content)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PictureWindows.Reach {
    fileprivate func covering(_ other: Self) -> Self {
        let step = (Self(margin: .zero, step: step) + Self(margin: .zero, step: other.step)).step
        return Self(margin: margin.flatMap { margin in other.margin.map { other in pointwiseMax(margin, other) } }, step: step)
    }
}

extension RenderingError.Refusal { func within(_ owner: String) -> Self { Self(reason, at: place.map { place in "\(owner).\(place)" } ?? owner, row: row, value: value, stating: description) } }

extension CGSize {
    init(_ extent: SIMD2<Float>) { self.init(width: CGFloat(extent.x), height: CGFloat(extent.y)) }

    var extent: SIMD2<Float> { SIMD2(Float(width), Float(height)) }
}

extension UnitPoint { var vector: SIMD2<Float> { SIMD2(Float(x), Float(y)) } }
