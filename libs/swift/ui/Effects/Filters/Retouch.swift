internal import Algorithms
internal import Containers
internal import CoreGraphics
internal import Encoding
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Retouch: ComputeEffect {
    @TaggedCodable(tag: "kind") public enum Holes: Sendable {
        case marked(_ mask: Following)
        case defects(_ search: imaging_defects = .standard, betweenFrames: Bool = false)
    }

    @TaggedCodable(tag: "kind") public enum Donor: Sendable {
        case frame(_ offset: Int)
        case place(_ offset: SIMD2<Float>)
        case picture(_ picture: FieldPicture, as: imaging_repair_donor = .init(.recorded), motion: FieldPicture? = nil)

        fileprivate var frameOffset: Int? {
            switch self {
            case .frame(let offset): offset
            case .place, .picture: nil
            }
        }
    }

    private struct Shot {
        let picture: any MTLTexture
        let holes: any MTLTexture
        var number = 0
    }

    @Init(label: "_") public var holes: Holes
    public var donors: [Donor] = []
    public var repair: imaging_picture_repair = .init(matching: nil)
    public var source: Following? = nil
    public var flow: imaging_flow = .footage
    public var span: EffectLength = .share(1.0 / 1080)
    public var clock: SimulationClock = SimulationClock(stepsPerSecond: 24)
}

extension Retouch {
    public static let dust = Self(.defects(), repair: .init(matching: .init(within: 22)))
    public static let film = Self(.defects(betweenFrames: true), donors: [.frame(-1), .frame(1)], repair: .init(matching: nil, grain: .init(amount: 1)))

    private var masks: [Field] {
        switch holes {
        case .marked(let mask): [source?.field, mask.field].compactMap(\.self)
        case .defects: [source?.field].compactMap(\.self)
        }
    }
    private var given: [FieldPicture] {
        donors.flatMap { donor -> [FieldPicture] in
            switch donor {
            case .picture(let picture, _, let motion): [picture, motion].compactMap(\.self)
            case .frame, .place: []
            }
        }
    }

    public var drivers: EffectDriver { [masks.drivers, given.drivers, neighbors == nil ? [] : .clock] }
    public var authoredColors: [EffectColor] { masks.authoredColors + given.authoredColors }
    public var appliesLimit: Bool { (neighbors?.span.upperBound ?? 0) > 0 }

    private var excess: [RenderingError.Refusal] {
        let farthest = Double(Pass.Plan.Past.longestInterval)
        let crowded = RenderingError.Refusal.count(donors.count, within: 0...repair.donorLimit, at: "donors")
        let astray = donors.enumerated().compactMap { index, donor in
            donor.frameOffset.flatMap { offset -> RenderingError.Refusal? in
                Double(offset).magnitude > farthest ? .init(Double(offset), outside: -farthest...farthest, at: "donors[\(index)]", titled: "The frame of a donor") : nil
            }
        }
        return astray + [crowded].compactMap(\.self)
    }

    private var detection: (search: imaging_defects, compares: Bool)? {
        switch holes {
        case .marked: nil
        case .defects(let search, let compares): (search, compares)
        }
    }

    public func sourceTime(at time: Double) -> Double { time + (neighbors?.lead ?? 0) }

    public func refusals(in frame: EffectFrame) -> [RenderingError.Refusal] {
        let scale = Float(frame.pixels(span))
        let sought = detection?.search.scaled(by: scale).refusals ?? []
        return filling(by: scale).refusals + flow.refusals + sought + excess
    }

    private func filling(by scale: Float) -> imaging_picture_repair {
        let spot = detection.map { search, compares in compares ? 0 : 2 * (search.spots + search.growth) } ?? 0
        return repair.with { filling in
            (filling.search.reach, filling.search.aside) = (scale * repair.search.reach, scale * repair.search.aside)
            filling.widest = scale * (repair.widest > 0 ? repair.widest : spot)
        }
    }

    // --- [TIME]

    private var neighbors: (span: ClosedRange<Int>, lead: Double)? {
        let beside = detection?.compares == true ? [-1, 1] : []
        return chain(donors.lazy.compactMap(\.frameOffset), beside).minAndMax().map { ends in
            let span = min(0, ends.min)...max(0, ends.max)
            return (span, Double(span.upperBound) / clock.stepsPerSecond)
        }
    }

    // --- [TEXTURES]

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        try RenderingError.require(count: Int(repair.searches), within: 0...1, at: "repair.searches", of: "searches")
        try RenderingError.require(none: excess)
        let (light, encoding) = try textures.working(.linear, in: frame, into: &graph)
        let scale = Float(frame.pixels(span))
        let filling = filling(by: scale).held
        let selection = detection.map { search, compares in Holes.defects(search.scaled(by: scale, light: frame.context.luminance(of: light)).held, betweenFrames: compares) } ?? holes
        let working = frame.with { working in working.context.destination = frame.context.destination.linear }
        let offsets = Set(donors.lazy.compactMap(\.frameOffset))
        let (shown, beside) = try shots(of: light, by: selection, from: offsets, textures, in: working, into: &graph)

        let spread = filling.with { spread in (spread.searches, spread.grain.amount) = (0, 0) }
        func filled(_ shot: Shot) throws(RenderingError) -> any MTLTexture {
            let around = try graph.effectTexture(like: light, format: .rgba16Float, label: "Effects.Retouch.Around")
            try graph.encode(try spread.plan(of: shot.picture, marked: shot.holes, from: [], into: around))
            return around
        }

        func donor(_ shot: Shot, moving motion: any MTLTexture) throws(RenderingError) -> (record: imaging_repair_donor, picture: any MTLTexture, motion: (any MTLTexture)?) {
            let whole = Following(working.laid(shot.holes), at: [.init(0.25 / 255, 1), .init(0.75 / 255, 0)], lane: .w)
            let picture = try graph.picture(of: working.laid(shot.picture).combined(.product, with: whole.answered), over: textures, format: .rgba16Float, in: working)
            return (imaging_repair_donor(.recorded, motion: shading_motion_field_displacement(1)), picture, motion)
        }

        let still = try beside.isEmpty ? shown.picture : filled(shown)
        let frames = try beside.mapKeyedValues { offset, shot throws(RenderingError) in
            let around = try filled(shot)
            let result = try graph.encode(flow.held.plan(from: still, to: around, making: [.forward]))
            let motion = try RenderingError.require(result[imaging_flow_role.forward]?.texture, or: .unavailable(.plan))
            let source = try offsets.contains(offset) ? donor(shot, moving: motion) : nil
            return (picture: around, motion: motion, donor: source)
        }

        let marks: any MTLTexture
        switch (selection, frames[-1], frames[1]) {
        case (.defects(let search, true), let before?, let after?):
            marks = try graph.effectTexture(like: light, format: .rgba8Unorm, label: "Effects.Retouch.Marks")
            try graph.encode(search.plan(of: shown.picture, between: (before: (before.picture, before.motion), after: (after.picture, after.motion)), into: marks))
        default: marks = shown.holes
        }

        let given = try donors.map { donor throws(RenderingError) -> (record: imaging_repair_donor, picture: any MTLTexture, motion: (any MTLTexture)?)? in
            switch donor {
            case .frame(let offset): return frames[offset]?.donor
            case .place(let offset): return (imaging_repair_donor(.copied, offset: (scale * offset).rounded(.toNearestOrAwayFromZero)), shown.picture, nil)
            case .picture(let picture, let record, let motion):
                let moved = try graph.texture(laying: motion?.holding(.data), over: textures, in: frame)
                return try graph.texture(laying: picture, as: encoding, over: textures, in: frame).map { picture in (record, picture, moved) }
            }
        }.compactMap(\.self)
        let allowed = try source.map { mask throws(RenderingError) in try graph.picture(of: mask, over: textures.with { held in held.source = shown.picture }, in: working) }
        let repaired = try graph.effectTexture(like: light, format: .rgba16Float, label: "Effects.Retouched")
        let seeded = filling.with { filling in filling.search.seed &+= UInt32(truncatingIfNeeded: shown.number) }
        try graph.encode(try seeded.plan(of: shown.picture, marked: marks, from: given, within: allowed, into: repaired))
        func original() throws(RenderingError) -> EffectTextures {
            let under = try graph.effectTexture(like: textures.destination, format: textures.destination.pixelFormat.working(on: textures.destination.device), label: "Effects.Retouch.Shown")
            try textures.with { held in held.destination = under }.present(shown.picture, as: encoding, in: frame, into: &graph)
            return textures.with { held in held.source = under }
        }
        let base = try textures.limit?.isWhole == false ? original() : textures
        try base.mixed(in: frame, into: &graph) { textures, frame, graph throws(RenderingError) in try textures.present(repaired, as: encoding, in: frame, into: &graph) }
    }

    // --- [FRAMES]

    private func holes(of picture: any MTLTexture, by selection: Holes, _ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        switch selection {
        case .marked(let mask): return try graph.picture(of: mask.answered, over: textures.with { held in held.source = picture }, format: .rgba8Unorm, in: frame)
        case .defects(let search, _):
            let marks = try graph.effectTexture(like: picture, format: .rgba8Unorm, label: "Effects.Retouch.Holes")
            try graph.encode(search.plan(of: picture, into: marks))
            return marks
        }
    }

    private func shots(
        of light: any MTLTexture, by selection: Holes, from offsets: Set<Int>, _ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph
    ) throws(RenderingError) -> (shown: Shot, beside: [Int: Shot]) {
        let (span, lead): (ClosedRange<Int>, Double)
        switch neighbors {
        case nil: return (Shot(picture: light, holes: try holes(of: light, by: selection, textures, in: frame, into: &graph)), [:])
        case let timing?: (span, lead) = timing
        }
        let (kept, newest) = try textures.session.recording(
            Self.self, spanning: span.upperBound - span.lowerBound, at: "donors", over: light.extent, formats: [.rgba16Float, .rgba8Unorm], clock: clock, in: frame, lead: lead, into: &graph,
            make: { allocator throws(RenderingError) in
                Shot(
                    picture: try allocator.texture(width: light.width, height: light.height, pixelFormat: .rgba16Float, label: "Effects.Retouch.Picture"),
                    holes: try allocator.texture(width: light.width, height: light.height, pixelFormat: .rgba8Unorm, label: "Effects.Retouch.Holes"))
            },
            step: { slot, step, graph throws(RenderingError) in
                let marks = try holes(of: light, by: selection, textures, in: frame.at(step.time), into: &graph)
                return try ImagePresentation.copy(light, into: slot.picture) + [.copy(from: marks, to: slot.holes)]
            })
        let index = max(newest - span.upperBound, 0)
        let current = kept[index % kept.count]
        let shown = Shot(picture: current.picture, holes: try holes(of: current.picture, by: selection, textures, in: frame, into: &graph), number: index)
        try graph.encode(.copy(from: shown.holes, to: current.holes))
        let compares = detection?.compares == true && index > 0 && index < newest
        let beside = (compares ? offsets.union([-1, 1]) : offsets).lazy.filter { offset in offset != 0 && offset >= -index && offset <= newest - index }
        return (shown, Dictionary(uniqueKeysWithValues: beside.map { offset in (offset, kept[(index + offset) % kept.count]) }))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_defects {
    fileprivate func scaled(by scale: Float, light: SIMD3<Float>? = nil) -> Self {
        with { defects in
            defects.search.light = light.map { weights in imaging_light_weights(weights) } ?? search.light
            (defects.search.reach, defects.spots, defects.growth) = (scale * search.reach, scale * spots, scale * growth)
        }
    }
}
