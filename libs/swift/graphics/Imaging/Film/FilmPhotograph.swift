public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FilmWear: Sendable {
    public var marks: [Film_marks] = []
    public var events: [Film_event] = []
    public var points: [Film_point] = []

    fileprivate func following(_ record: some BitwiseCopyable) -> Pass.Argument {
        let head: [UInt8] = withUnsafeBytes(of: record) { unsafe Array($0) }
        let rows: [[UInt8]] = [marks.withUnsafeBytes { unsafe Array($0) }, events.withUnsafeBytes { unsafe Array($0) }, points.withUnsafeBytes { unsafe Array($0) }]
        return .bytes(head + rows.joined())
    }

    fileprivate func withRecord<Value>(_ body: (Film_wear) -> Value) -> Value {
        marks.withUnsafeBufferPointer { marks in
            events.withUnsafeBufferPointer { events in
                points.withUnsafeBufferPointer { points in
                    unsafe body(
                        Film_wear(marks: marks.baseAddress, mark_count: marks.count, events: events.baseAddress, event_count: events.count, points: points.baseAddress, point_count: points.count))
                }
            }
        }
    }
}

@MemberwiseInit(.public) public struct FilmPhotograph: Sendable {
    @MemberwiseInit(.public) public struct Strip: Sendable {
        public var grain: SIMD3<Float> = .zero
        public var reel: UInt32 = 0
        public var damage: Film_damage? = nil
        public var wear: FilmWear = .init()

        fileprivate func withRecord<Value>(_ body: (Film_strip) -> Value) -> Value {
            unsafe damage.withPointer { damage in unsafe wear.withRecord { wear in unsafe body(Film_strip(grain: .init(grain), reel: reel, damage: damage, wear: wear)) } }
        }
    }

    @MemberwiseInit(.public) public struct Passage: Sendable {
        public var gate: Film_gate? = nil
        public var wear: FilmWear = .init()

        fileprivate func withRecord<Value>(_ body: (Film_passage) -> Value) -> Value {
            unsafe gate.withPointer { gate in unsafe wear.withRecord { wear in unsafe body(Film_passage(gate: gate, wear: wear)) } }
        }
    }

    public var process: Film_process = .tungsten
    public var gauge: Film_gauge = .super35
    public var exposure: Film_exposure = .init(light: .color, shortest: 0, interval: 0, flicker: 0)
    public var seconds: Double = 0
    public var first: Int32 = 0
    public var stop: imaging_film_stop? = nil
    public var burn: Imaging_film_burn? = nil
    public var origin: metal_grid_origin = .init()
    public var frame: SIMD2<UInt32> = .zero
    public var finish: Film_finish = .init(color: 1)
    public var camera: Strip = .init()
    public var print: Strip = .init()
    public var printGauge: Film_gauge = .init()
    public var taking: Passage = .init()
    public var showing: Passage = .init()
    public var leaks: [Light_leak] = []
    public var pictures: [film_role: any MTLTexture] = [:]

    public func sceneTime(at time: Double) -> Double {
        let shot = seconds + time
        return gauge.rate == 0 ? -seconds : Double(gauge.index(at: shot - (stop?.stood(at: shot) ?? 0))) / Double(gauge.rate) - seconds
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) -> [Pass] { [.plan(plan(reading: [.scene: .texture(source)], writing: [.picture: .texture(target)]))] }

    public func plan(
        size: SIMD2<Int>? = nil, reading: [film_role: Pass.Plan.Resource?], writing: [film_role: Pass.Plan.Resource] = [:], making: Set<film_role> = [], stream: Pass.Plan.Stream? = nil,
        after before: Double = .infinity
    ) -> Pass.Plan {
        let held = pictures.mapValues { picture in Pass.Plan.Resource?.some(.texture(picture)) }
        return Pass.Plan(size: size, reading: held.merging(reading) { _, given in given }, writing: writing, making: making, stream: stream, library: .imaging) { request, storage, bytes, refusal in
            unsafe withRecord(after: before) { record in withUnsafePointer(to: record) { record in unsafe imaging_film_plan(record, request, storage, bytes, refusal) } }
        }
    }

    private func withRecord<Value>(after before: Double, _ body: (Film_photograph) -> Value) -> Value {
        unsafe camera.withRecord { camera in
            unsafe print.withRecord { print in
                unsafe taking.withRecord { taking in
                    unsafe showing.withRecord { showing in
                        unsafe stop.withPointer { stop in
                            unsafe burn.withPointer { burn in
                                leaks.withUnsafeBufferPointer { leaks in
                                    unsafe body(
                                        Film_photograph(
                                            process: process, gauge: gauge, exposure: exposure, seconds: seconds, first: first, stop: stop, burn: burn, before: before, origin: origin,
                                            width: frame.x, height: frame.y, finish: finish, camera: camera, print: print, print_gauge: printGauge, taking: taking, showing: showing,
                                            leaks: leaks.baseAddress, leak_count: leaks.count))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        let place = Film_frame(gauge: .init(), stage: .camera, index: frame, reel: seed, pixel: pixelMicrometers, origin: origin)
        self.init(scan: .init(), grain: .init(frame: place, amount: .init(amount), crystals: film_crystals(film)), chroma: chroma)
    }
}

extension Optional where Wrapped: BitwiseCopyable {
    fileprivate func withPointer<Value>(_ body: (UnsafePointer<Wrapped>?) -> Value) -> Value {
        switch self {
        case let held?: withUnsafePointer(to: held) { pointer in unsafe body(pointer) }
        case nil: unsafe body(nil)
        }
    }
}

extension Film_marking {
    fileprivate mutating func carry(_ wear: FilmWear) throws(RenderingError) {
        let (populations, bursts) = (Int(Film_damage_limit.film_damage_limit_populations.rawValue), Int(Film_damage_limit.film_damage_limit_events.rawValue))
        try RenderingError.require(wear.marks.count <= populations, .capacity(wear.marks.count, limit: populations))
        try RenderingError.require(wear.events.count <= bursts, .capacity(wear.events.count, limit: bursts))
        try RenderingError.require(wear.marks.allSatisfy { mark in Int(mark.first_point) + Int(mark.points) <= wear.points.count } && frame.pixel.isFinite && frame.pixel > 0, .parameters)
        (marks, events) = (UInt32(wear.marks.count), UInt32(wear.events.count))
    }
}

extension Film_damage {
    public func passes(
        from picture: any MTLTexture, on stock: Film_stock = .vision_2383, wear: FilmWear = .init(), drawings: (any MTLTexture)? = nil, guide: (any MTLTexture)? = nil, into target: any MTLTexture
    ) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([picture], target)
        var record = self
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
        try RenderingError.require(focal_length.isFinite && focal_length > 0 && opening.isFinite && opening >= 0, .parameters)
        var record = self
        try record.marking.carry(wear)
        return [ImageGPU.kernel("imaging_film_gate", into: target, reading: [light, drawings, guide], buffers: [wear.following(record)])]
    }
}

extension Light_leak {
    public static func passes(_ leaks: [Self], over picture: (any MTLTexture)? = nil, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        let limit = Int(light_leak_limit_leaks.rawValue)
        try ImageGPU.match([picture].compactMap(\.self), target)
        try RenderingError.require(leaks.count <= limit, .capacity(leaks.count, limit: limit))
        try RenderingError.require(leaks.allSatisfy { leak in leak.frame.pixel > 0 && leak.distance > 0 && leak.reach > 0 && leak.exposure.isFinite }, .parameters)
        return [ImageGPU.kernel("imaging_light_leak", into: target, reading: [picture], buffers: [.bytes(leaks.withUnsafeBytes { unsafe Array($0) }), .value(UInt32(leaks.count))])]
    }
}
