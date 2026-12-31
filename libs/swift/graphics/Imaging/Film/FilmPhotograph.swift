internal import Encoding
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct FilmWear: RecordGroup, Sendable {
    public var marks: [imaging_film_marks] = []
    public var events: [imaging_film_event] = []
    public var points: [imaging_film_point] = []

    public mutating func hold(in holder: inout RecordHolder) {
        holder.hold(&marks)
        holder.hold(&events)
        holder.hold(&points)
    }

    fileprivate func record(in arena: RecordArena) -> imaging_film_wear {
        unsafe imaging_film_wear(marks: arena.list(marks), mark_count: marks.count, events: arena.list(events), event_count: events.count, points: arena.list(points), point_count: points.count)
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct FilmPhotograph: RecordGroup, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Strip: RecordGroup, Sendable {
        public var grain: SIMD3<Float> = .zero
        public var reel: UInt32 = 0
        public var damage: imaging_film_damage? = nil
        public var wear: FilmWear = .init()

        public mutating func hold(in holder: inout RecordHolder) {
            holder.hold(&damage)
            wear.hold(in: &holder)
        }

        fileprivate func record(in arena: RecordArena) -> imaging_film_strip { unsafe imaging_film_strip(grain: .init(grain), reel: reel, damage: arena.list(damage), wear: wear.record(in: arena)) }
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Passage: RecordGroup, Sendable {
        public var gate: imaging_film_gate? = nil
        public var wear: FilmWear = .init()

        public mutating func hold(in holder: inout RecordHolder) {
            holder.hold(&gate)
            wear.hold(in: &holder)
        }

        fileprivate func record(in arena: RecordArena) -> imaging_film_passage { unsafe imaging_film_passage(gate: arena.list(gate), wear: wear.record(in: arena)) }
    }

    public var process: imaging_film_process = .tungsten
    public var gauge: imaging_film_gauge = .super35
    public var exposure: imaging_film_exposure = .init(light: .color, shortest: 0, interval: 0, flicker: 0)
    public var seconds: Double = 0
    public var first: Int32 = 0
    public var starting: Float = 0
    public var settling: Float = 1
    public var length: Int = 0
    public var ending: Float = 0
    public var slowing: Float = 5
    public var stop: imaging_film_stop? = nil
    public var burn: imaging_film_burn? = nil
    public var origin: shading_kernel_origin = .init()
    public var straight: Bool = false
    public var frame: SIMD2<UInt32> = .zero
    public var finish: imaging_film_finish = .init(color: 1)
    public var camera: Strip = .init()
    public var print: Strip = .init()
    public var printGauge: imaging_film_gauge = .init()
    public var taking: Passage = .init()
    public var showing: Passage = .init()
    public var leaks: [imaging_light_leak] = []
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
        var stated: imaging_film_gauge? = printGauge == imaging_film_gauge() ? nil : printGauge
        holder.hold(&stated)
        printGauge = stated ?? printGauge
        taking.hold(in: &holder)
        showing.hold(in: &holder)
        holder.hold(&leaks)
    }

    public func sceneTime(at time: Double) -> Double {
        let shot = seconds + time
        let running = shot - (stop?.stood(at: shot) ?? 0)
        return (gauge.rate == 0 ? running : Double(gauge.index(at: running)) / Double(gauge.rate)) - seconds
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [.plan(try plan(reading: [.scene: .texture(source)], writing: [.picture: .texture(target)]))]
    }

    public func plan(
        size: SIMD2<Int>? = nil, reading: [imaging_film_role: Pass.Plan.Resource?], writing: [imaging_film_role: Pass.Plan.Resource] = [:], making: Set<imaging_film_role> = [],
        stream: Pass.Plan.Stream? = nil, after before: Double = .infinity
    ) throws(RenderingError) -> Pass.Plan {
        try RenderingError.require(none: refusals(in: ()))
        let (film, read) = (held, try pictures.resolved(beside: reading, writing: writing))
        return unsafe Pass.Plan(imaging_film_plan, size: size, reading: read, writing: writing, making: making, stream: stream, library: .imaging) { arena in
            unsafe imaging_film_photograph(
                process: film.process, gauge: film.gauge, print_gauge: film.printGauge, exposure: film.exposure, seconds: film.seconds, first: film.first, starting: film.starting,
                settling: film.settling, length: UInt32(clamping: film.length), ending: film.ending, slowing: film.slowing, stop: arena.list(film.stop), burn: arena.list(film.burn), before: before,
                origin: film.origin, straight: film.straight ? 1 : 0, whole: shading_kernel_origin(x: film.frame.x, y: film.frame.y), finish: film.finish, camera: film.camera.record(in: arena),
                print: film.print.record(in: arena), taking: film.taking.record(in: arena), showing: film.showing.record(in: arena), leaks: arena.list(film.leaks), leak_count: film.leaks.count)
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct WornPicture: Ranged, RecordGroup, Sendable {
    public var stock: imaging_film_stock = .vision_2383
    public var leaks: [imaging_light_leak] = []
    public var damage: imaging_film_damage? = nil
    public var gate: imaging_film_gate? = nil
    public var wear: FilmWear = .init()
    public var pictures: [imaging_film_wear_role: FieldPicture] = [:]

    public mutating func hold(in holder: inout RecordHolder) {
        holder.hold(&stock)
        holder.hold(&leaks)
        holder.hold(&damage)
        holder.hold(&gate)
        wear.hold(in: &holder)
    }

    public func passes(from picture: (any MTLTexture)? = nil, on frame: imaging_film_frame, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        [.plan(try plan(on: frame, reading: picture.map { picture in [.picture: .texture(picture)] } ?? [:], writing: [.shown: .texture(target)]))]
    }

    public func plan(
        on frame: imaging_film_frame, size: SIMD2<Int>? = nil, reading: [imaging_film_wear_role: Pass.Plan.Resource?], writing: [imaging_film_wear_role: Pass.Plan.Resource] = [:],
        making: Set<imaging_film_wear_role> = []
    ) throws(RenderingError) -> Pass.Plan {
        try RenderingError.require(none: refusals)
        let (film, read) = (held, try pictures.resolved(beside: reading, writing: writing))
        return unsafe Pass.Plan(imaging_film_wear_plan, size: size, reading: read, writing: writing, making: making, stream: nil, library: .imaging) { arena in
            unsafe imaging_film_wearing(
                frame: frame, stock: arena.list(film.stock), leaks: arena.list(film.leaks), leak_count: film.leaks.count, damage: arena.list(film.damage), gate: arena.list(film.gate),
                wear: film.wear.record(in: arena))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Dictionary where Key: RawRepresentable<UInt32>, Value == FieldPicture {
    fileprivate func resolved(beside reading: [Key: Pass.Plan.Resource?], writing: [Key: Pass.Plan.Resource]) throws(RenderingError) -> [Key: Pass.Plan.Resource?] {
        let written = writing.sorted { one, other in one.key.rawValue < other.key.rawValue }.compactMap(\.value.texture)
        let read = reading.sorted { one, other in one.key.rawValue < other.key.rawValue }.compactMap { _, given in given?.texture }
        let device = (written + read).first?.device
        let absent = filter { role, _ in reading.index(forKey: role) == nil }
        return try absent.mapValues { picture throws(RenderingError) in Pass.Plan.Resource?.some(.texture(try picture.texture(on: device))) }.merging(reading) { _, given in given }
    }
}

extension imaging_film_role: @retroactive CodingKeyRepresentable {}

extension imaging_film_wear_role: @retroactive CodingKeyRepresentable {}

extension imaging_film_burning {
    public func passes(from picture: any MTLTexture, into light: any MTLTexture, following stream: Pass.Plan.Stream? = nil) -> [Pass] {
        [.plan(plan(reading: [.picture: .texture(picture)], writing: [.transmitted: .texture(light)], stream: stream))]
    }

    public func plan(
        reading: [imaging_film_burn_role: Pass.Plan.Resource?], writing: [imaging_film_burn_role: Pass.Plan.Resource] = [:], making: Set<imaging_film_burn_role> = [], stream: Pass.Plan.Stream? = nil
    ) -> Pass.Plan { Pass.Plan(unsafe imaging_film_burn_plan, self, reading: reading, writing: writing, making: making, stream: stream, library: .imaging) }
}

extension imaging_film_stage {
    public init(_ stock: imaging_film_stock) {
        self = .metered
        self.stock = stock
    }
}

extension imaging_film_process {
    public init(exposing camera: imaging_film_stage, printedOn print: imaging_film_stage? = nil, by printing: imaging_film_printing = .timed, shownBy projection: imaging_film_projection = .xenon) {
        self.init(camera: camera, print: print ?? .init(), printing: printing, projection: projection, working: shading_color_gamut.rec709)
    }
}

extension imaging_picture_grain {
    public init(_ film: imaging_film_stage, pixelMicrometers: Float, amount: SIMD3<Float> = .one, chroma: Float = 1, origin: shading_kernel_origin = .init(), seed: UInt32 = 0, frame: Int32 = 0) {
        let place = imaging_film_frame(gauge: .init(), stage: .camera, index: frame, reel: seed, pixel: pixelMicrometers, origin: origin, motion: .init())
        self.init(scan: .init(), grain: .init(frame: place, amount: .init(amount), crystals: imaging_film_crystals_of(film)), chroma: chroma)
    }
}
