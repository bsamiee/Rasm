internal import Algorithms
internal import Darwin
public import ParametersLayout
public import Rendering
internal import SchedulingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct VectorPenLine: Equatable, Sendable {
    public let path: VectorPath
    public let samples: [vector_pen_sample]
}

extension VectorPenLine {
    public static func fitted(to hand: [vector_pen_sample], by smoothing: vector_smoothing = .clean) throws(RenderingError) -> Self {
        try made { storage, size, refusal in withUnsafePointer(to: smoothing) { smoothing in unsafe vector_paths_fit(hand, hand.count, smoothing, storage, size, refusal) } }[0]
    }

    public func sampling(every spacing: Float, _ field: (SIMD2<Float>) -> SIMD4<Float>) -> Self {
        func read(_ sample: vector_pen_sample) -> vector_pen_sample {
            var row = sample
            row.values = field(row.place)
            return row
        }
        let rows = zip(samples, samples.dropFirst()).flatMap { from, to -> [vector_pen_sample] in
            let count = spacing > 0 ? max(1, Int(ceil((to.distance - from.distance) / spacing))) : 1
            return (0..<count).map { index in
                let t = Float(index) / Float(count)
                func turn(_ a: Float, _ b: Float) -> Float { (a + t * (b - a).remainder(dividingBy: 2 * .pi)).remainder(dividingBy: 2 * .pi) }
                return read(
                    vector_pen_sample(
                        place: from.place + (to.place - from.place) * t, distance: from.distance + (to.distance - from.distance) * t, pressure: from.pressure + (to.pressure - from.pressure) * t,
                        altitude: from.altitude + (to.altitude - from.altitude) * t, azimuth: turn(from.azimuth, to.azimuth), roll: turn(from.roll, to.roll),
                        time: from.time + (to.time - from.time) * t, values: .zero))
            }
        }
        return Self(path: path, samples: rows + samples.suffix(1).map(read))
    }

    public static func drawn(_ paths: [VectorPath], by hand: vector_hand) throws(RenderingError) -> [Self] {
        try RecordArena.with { arena throws(RenderingError) in
            var drawing = unsafe VectorPath.lent(paths, by: arena)
            return try made { storage, size, refusal in withUnsafePointer(to: hand) { hand in unsafe vector_paths_draw_by_hand(&drawing, hand, storage, size, refusal) } }
        }
    }

    @safe static func made(_ write: (UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>) -> Int) throws(RenderingError) -> [Self] {
        let needed = try unsafe RenderingError.written { refusal in unsafe write(nil, 0, refusal) }
        let storage = unsafe UnsafeMutableRawBufferPointer.allocate(byteCount: needed, alignment: RecordArena.alignment)
        defer { unsafe storage.deallocate() }
        let written = try unsafe RenderingError.written { refusal in unsafe write(storage.baseAddress, storage.count, refusal) }
        try RenderingError.require(written <= storage.count, .capacity(written, limit: storage.count))
        return unsafe lines(in: storage.load(as: vector_paths.self))
    }

    @unsafe private static func lines(in made: vector_paths) -> [Self] {
        func rows<Row: BitwiseCopyable>(_ first: UnsafePointer<Row>?, _ count: Int) -> [Row] { unsafe Array(UnsafeBufferPointer(start: first, count: first == nil ? 0 : count)) }
        let paths = unsafe rows(made.paths, made.path_count)
        let outlines = unsafe VectorPath.paths(paths, verbs: rows(made.verbs, made.verb_count), points: rows(made.points, made.point_count), weights: rows(made.weights, made.weight_count))
        let samples = unsafe rows(made.samples, made.sample_count)
        let ends = paths.map { path in Int(path.sample_count) }.reductions(0, +)
        return zip(outlines, zip(ends, ends.dropFirst())).map { path, own in Self(path: path, samples: Array(samples[own.0..<own.1])) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VectorPath {
    public func clearing(_ pixels: [SIMD4<Float>], width: UInt32, by gap: Float, frame: packed_float3x2 = .unplaced) throws(RenderingError) -> [Self] {
        try RecordArena.with { arena throws(RenderingError) in
            var path = unsafe Self.lent([self], by: arena)
            @unsafe func clear(_ first: UnsafePointer<SIMD4<Float>>) throws(RenderingError) -> [Self] {
                let clearance = unsafe vector_clearance(pixels: pixels.isEmpty ? nil : first, count: pixels.count, width: width, frame: frame, gap: gap)
                return try VectorPenLine.made { storage, size, refusal in unsafe vector_paths_clear(&path, clearance, storage, size, refusal) }.map(\.path)
            }
            return try unsafe clear(pixels)
        }
    }

    public func blended(to other: Self, steps: UInt32, spacing: Float, starts: SIMD2<Float> = .zero, exponent: Float = 1) throws(RenderingError) -> [Self] {
        try RecordArena.with { arena throws(RenderingError) in
            let blend = vector_path_blend(starts: starts, exponent: exponent, spacing: spacing, steps: steps)
            var from = unsafe Self.lent([self], by: arena)
            var to = unsafe Self.lent([other], by: arena)
            return try VectorPenLine.made { storage, size, refusal in unsafe vector_paths_blend(&from, &to, blend, storage, size, refusal) }.map(\.path)
        }
    }

    public static func hatched(_ area: [Self], by hatches: [vector_hatch], rule: vector_fill_rule = .nonzero) throws(RenderingError) -> [Self] {
        try RecordArena.with { arena throws(RenderingError) in
            var paths = unsafe lent(area, by: arena)
            return try VectorPenLine.made { storage, size, refusal in unsafe vector_paths_hatch(hatches, hatches.count, &paths, rule, storage, size, refusal) }.map(\.path)
        }
    }
}

extension vector_hatch {
    public var stations: [vector_station] {
        let isLoose = family.dashes == 0 && family.marks.length > 0
        let rows = unsafe [vector_station](unsafeUninitializedCapacity: Int(vector_marks_station_count)) { rows, count in
            unsafe vector_marks_stations(family.marks, rows.baseAddress.unsafelyUnwrapped)
            count = rows.count
        }
        return isLoose ? rows : []
    }
}

extension vector_hand {
    public func measured(from strokes: [[vector_pen_sample]], by smoothing: vector_smoothing = .clean) -> Self {
        let samples = strokes.flatMap(\.self)
        let rows = strokes.map { stroke in vector_path(verb_count: 0, sample_count: UInt32(stroke.count), seed: 0) }
        @unsafe func measure(_ paths: UnsafePointer<vector_path>, _ hand: UnsafePointer<vector_pen_sample>) -> Self {
            let recorded = unsafe vector_paths(
                paths: paths, path_count: rows.count, verbs: nil, verb_count: 0, points: nil, point_count: 0, weights: nil, weight_count: 0, samples: hand, sample_count: samples.count)
            return unsafe vector_hand_measured(self, recorded, smoothing)
        }
        return unsafe measure(rows, samples)
    }
}

extension VectorLine {
    public init(
        _ line: VectorPenLine, width: Float, color: SIMD4<Float>, style: VectorStrokeStyle = .standard, controls: [VectorStrokeStyle.Control] = [.width(by: .pressure)], medium: vector_medium? = nil,
        pressed: (SIMD2<Float>) -> Float = { _ in 1 }
    ) {
        let leans = line.samples.map { sample -> SIMD2<Float> in
            let across: Float = cos(sample.altitude)
            return across * SIMD2<Float>(cos(sample.azimuth), sin(sample.azimuth))
        }
        let leaned = leans.reduce(SIMD2<Float>.zero) { sum, lean in sum + lean }
        self.init(
            line.samples.map { sample in Point(sample.place, width: pressed(sample.place)) },
            stroke: VectorStroke(width: width, style: controls.isEmpty ? style : style.following(controls, along: line.samples)), color: color, medium: medium,
            lean: leaned / Float(max(leans.count, 1)))
    }
}
