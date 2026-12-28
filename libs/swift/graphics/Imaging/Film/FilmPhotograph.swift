internal import Encoding
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct FilmWear: RecordGroup, Sendable {
    public var marks: [Film_marks] = []
    public var events: [Film_event] = []
    public var points: [Film_point] = []

    public mutating func hold(in holder: inout RecordHolder) {
        holder.hold(&marks)
        holder.hold(&events)
        holder.hold(&points)
    }

    fileprivate func following(_ record: some BitwiseCopyable) -> Pass.Argument {
        let head: [UInt8] = withUnsafeBytes(of: record) { unsafe Array($0) }
        let rows: [[UInt8]] = [marks.withUnsafeBytes { unsafe Array($0) }, events.withUnsafeBytes { unsafe Array($0) }, points.withUnsafeBytes { unsafe Array($0) }]
        return .bytes(head + rows.joined())
    }

    fileprivate func record(in arena: RecordArena) -> Film_wear {
        unsafe Film_wear(marks: arena.list(marks), mark_count: marks.count, events: arena.list(events), event_count: events.count, points: arena.list(points), point_count: points.count)
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct FilmPhotograph: RecordGroup, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Strip: RecordGroup, Sendable {
        public var grain: SIMD3<Float> = .zero
        public var reel: UInt32 = 0
        public var damage: Film_damage? = nil
        public var wear: FilmWear = .init()

        public mutating func hold(in holder: inout RecordHolder) {
            holder.hold(&damage)
            wear.hold(in: &holder)
        }

        fileprivate func record(in arena: RecordArena) -> Film_strip {
            unsafe Film_strip(grain: .init(grain), reel: reel, damage: arena.list([damage].compactMap(\.self)), wear: wear.record(in: arena))
        }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Passage: RecordGroup, Sendable {
        public var gate: Film_gate? = nil
        public var wear: FilmWear = .init()

        public mutating func hold(in holder: inout RecordHolder) {
            holder.hold(&gate)
            wear.hold(in: &holder)
        }

        fileprivate func record(in arena: RecordArena) -> Film_passage { unsafe Film_passage(gate: arena.list([gate].compactMap(\.self)), wear: wear.record(in: arena)) }
    }

    public var process: Film_process = .tungsten
    public var gauge: Film_gauge = .super35
    public var exposure: Film_exposure = .init(light: .color, shortest: 0, interval: 0, flicker: 0)
    public var seconds: Double = 0
    public var first: Int32 = 0
    public var starting: Float = 0
    public var settling: Float = 1
    public var length: Int = 0
    public var ending: Float = 0
    public var slowing: Float = 5
    public var stop: imaging_film_stop? = nil
    public var burn: Imaging_film_burn? = nil
    public var origin: metal_grid_origin = .init()
    public var straight: Bool = false
    public var frame: SIMD2<UInt32> = .zero
    public var finish: Film_finish = .init(color: 1)
    public var camera: Strip = .init()
    public var print: Strip = .init()
    public var printGauge: Film_gauge = .init()
    public var taking: Passage = .init()
    public var showing: Passage = .init()
    public var leaks: [Light_leak] = []
    public var pictures: [imaging_film_role: FieldPicture] = [:]

    public mutating func hold(in holder: inout RecordHolder) {
        holder.hold(&process)
        holder.hold(&gauge)
        holder.hold(&exposure)
        holder.hold(&stop)
        holder.hold(&burn)
        holder.hold(&finish)
        camera.hold(in: &holder)
        print.hold(in: &holder)
        holder.hold(&printGauge)
        taking.hold(in: &holder)
        showing.hold(in: &holder)
        holder.hold(&leaks)
    }

    public func sceneTime(at time: Double) -> Double {
        let shot = seconds + time
        let running = shot - (stop?.stood(at: shot) ?? 0)
        return (gauge.rate == 0 ? running : Double(gauge.index(at: running)) / Double(gauge.rate)) - seconds
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] { [.plan(try plan(reading: [.scene: .texture(source)], writing: [.picture: .texture(target)]))] }

    public func plan(
        size: SIMD2<Int>? = nil, reading: [imaging_film_role: Pass.Plan.Resource?], writing: [imaging_film_role: Pass.Plan.Resource] = [:], making: Set<imaging_film_role> = [], stream: Pass.Plan.Stream? = nil,
        after before: Double = .infinity
    ) throws(RenderingError) -> Pass.Plan {
        let device = writing.values.lazy.compactMap(\.texture).first?.device ?? reading.values.lazy.compactMap { given in given?.texture }.first?.device
        let held = try pictures.mapValues { picture throws(RenderingError) in Pass.Plan.Resource?.some(.texture(try picture.texture(on: device))) }
        return Pass.Plan(size: size, reading: held.merging(reading) { _, given in given }, writing: writing, making: making, stream: stream, library: .imaging) { request, storage, bytes, refusal in
            let arena = RecordArena()
            let photograph = unsafe Film_photograph(
                process: process, gauge: gauge, print_gauge: printGauge, exposure: exposure, seconds: seconds, first: first, starting: starting, settling: settling,
                length: UInt32(clamping: length), ending: ending, slowing: slowing, stop: arena.list([stop].compactMap(\.self)),
                burn: arena.list([burn].compactMap(\.self)), before: before, origin: origin, straight: straight ? 1 : 0, whole: metal_grid_origin(x: frame.x, y: frame.y), finish: finish,
                camera: camera.record(in: arena), print: print.record(in: arena), taking: taking.record(in: arena), showing: showing.record(in: arena),
                leaks: arena.list(leaks), leak_count: leaks.count)
            return withExtendedLifetime(arena) { withUnsafePointer(to: photograph) { photograph in unsafe imaging_film_plan(photograph, request, storage, bytes, refusal) } }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension imaging_film_role: @retroactive CodingKeyRepresentable {}

extension Imaging_film_burning {
    public func passes(from picture: any MTLTexture, into light: any MTLTexture, following stream: Pass.Plan.Stream? = nil) -> [Pass] {
        [.plan(plan(reading: [.picture: .texture(picture)], writing: [.transmitted: .texture(light)], stream: stream))]
    }

    public func plan(
        reading: [imaging_film_burn_role: Pass.Plan.Resource?], writing: [imaging_film_burn_role: Pass.Plan.Resource] = [:], making: Set<imaging_film_burn_role> = [], stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan { Pass.Plan(unsafe imaging_film_burn_plan, self, reading: reading, writing: writing, making: making, stream: stream, library: .imaging) }
}

extension Film_stage {
    public init(_ stock: Film_stock) {
        self = .metered
        self.stock = stock
    }
}

extension Film_process {
    public init(exposing camera: Film_stage, printedOn print: Film_stage? = nil, by printing: Film_printing = .timed, shownBy projection: Film_projection = .xenon) {
        self.init(camera: camera, print: print ?? .init(), printing: printing, projection: projection, working: rec709_gamut)
    }
}

extension Picture_grain {
    public init(_ film: Film_stage, pixelMicrometers: Float, amount: SIMD3<Float> = .one, chroma: Float = 1, origin: metal_grid_origin = .init(), seed: UInt32 = 0, frame: Int32 = 0) {
        let place = Film_frame(gauge: .init(), stage: .camera, index: frame, reel: seed, pixel: pixelMicrometers, origin: origin, motion: .init())
        self.init(scan: .init(), grain: .init(frame: place, amount: .init(amount), crystals: film_crystals(film)), chroma: chroma)
    }
}

extension Film_marking {
    fileprivate mutating func carry(_ wear: FilmWear) throws(RenderingError) {
        let (populations, bursts) = (Int(Film_damage_limit.film_damage_limit_populations.rawValue), Int(Film_damage_limit.film_damage_limit_events.rawValue))
        try RenderingError.require(wear.marks.count <= populations, .capacity(wear.marks.count, limit: populations))
        try RenderingError.require(wear.events.count <= bursts, .capacity(wear.events.count, limit: bursts))
        let ends = wear.marks.map { mark in Int(mark.first_point) + Int(mark.points) }
        let isHeld = ends.allSatisfy { end in end <= wear.points.count }
        try RenderingError.require(isHeld && frame.pixel.isFinite && frame.pixel > 0, .parameters)
        (marks, events) = (UInt32(wear.marks.count), UInt32(wear.events.count))
    }
}

extension Film_damage {
    public func passes(
        from picture: any MTLTexture, on stock: Film_stock = .vision_2383, wear: FilmWear = .init(), drawings: (any MTLTexture)? = nil, guide: (any MTLTexture)? = nil, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([picture], target)
        try RenderingError.require(none: refusals)
        var record = held
        (record.depths, record.pictured) = (film_dye_depths(stock), 1)
        try record.marking.carry(wear)
        return [ImageGPU.kernel("imaging_film_damage", into: target, reading: [picture, drawings, guide], buffers: [wear.following(record)])]
    }
}

extension Film_gate {
    public func passes(
        from light: any MTLTexture, wear: FilmWear = .init(), drawings: (any MTLTexture)? = nil, guide: (any MTLTexture)? = nil, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([light], target)
        try RenderingError.require(none: refusals)
        var record = held
        try record.marking.carry(wear)
        return [ImageGPU.kernel("imaging_film_gate", into: target, reading: [light, drawings, guide], buffers: [wear.following(record)])]
    }
}

extension Light_leak {
    public static func passes(_ leaks: [Self], over picture: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let limit = Int(light_leak_limit_leaks.rawValue)
        try ImageGPU.match([picture].compactMap(\.self), target)
        try RenderingError.require(leaks.count <= limit, .capacity(leaks.count, limit: limit))
        try RenderingError.require(none: leaks.refusals)
        try RenderingError.require(leaks.allSatisfy { leak in leak.frame.pixel > 0 }, .parameters)
        return [ImageGPU.kernel("imaging_light_leak", into: target, reading: [picture], buffers: [.bytes(leaks.map(\.held).withUnsafeBytes { unsafe Array($0) }), .value(UInt32(leaks.count))])]
    }
}
