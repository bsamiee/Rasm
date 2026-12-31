internal import Algorithms
internal import Containers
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
        try made { arena, _, storage, size, refusal in unsafe vector_paths_fit(hand, hand.count, arena.value(smoothing), storage, size, refusal) }[0]
    }

    public func sampling(every spacing: Float, _ field: (SIMD2<Float>) -> SIMD4<Float>) throws(RenderingError) -> Self {
        let steps = samples.adjacentPairs().map { from, to in spacing > 0 ? max(1, ((Double(to.distance) - Double(from.distance)) / Double(spacing)).rounded(.up)) : 1 }
        try RenderingError.require(steps.reduce(1, +) <= Double(vector_curve_limit), .parameters)
        func read(_ sample: vector_pen_sample) -> vector_pen_sample { sample.with { row in row.values = field(row.place) } }
        let rows = zip(samples.adjacentPairs(), steps).flatMap { pair, count -> [vector_pen_sample] in
            let (from, to) = pair
            return (0..<Int(count)).map { index in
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
        try made(from: [paths]) { arena, paths, storage, size, refusal in unsafe vector_paths_draw_by_hand(paths, arena.value(hand), storage, size, refusal) }
    }

    @safe static func made(
        from inputs: [[VectorPath]] = [], by write: (RecordArena, UnsafePointer<vector_paths>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>) -> Int
    ) throws(RenderingError) -> [Self] {
        try RecordArena.with { arena throws(RenderingError) in
            let paths = unsafe arena.copy(inputs.map { input in unsafe VectorPath.lent(input, by: arena) })
            let needed = try unsafe RenderingError.written { refusal in unsafe write(arena, paths, nil, 0, refusal) }
            let storage = unsafe arena.room(needed)
            let written = try unsafe RenderingError.written { refusal in unsafe write(arena, paths, storage, needed, refusal) }
            try RenderingError.require(written <= needed, .capacity(written, limit: needed))
            return unsafe lines(in: storage.load(as: vector_paths.self))
        }
    }

    @unsafe private static func lines(in made: vector_paths) -> [Self] {
        func rows<Row>(_ first: UnsafePointer<Row>?, _ count: Int) -> UnsafeBufferPointer<Row> { unsafe UnsafeBufferPointer(start: first, count: count) }
        let (paths, samples) = unsafe (rows(made.paths, made.path_count), rows(made.samples, made.sample_count))
        let outlines = unsafe VectorPath.paths(paths, verbs: rows(made.verbs, made.verb_count), points: rows(made.points, made.point_count), weights: rows(made.weights, made.weight_count))
        let ends = unsafe paths.map { path in Int(path.sample_count) }.offsets
        return zip(outlines, zip(ends, ends.dropFirst())).map { path, own in unsafe Self(path: path, samples: Array(samples[own.0..<own.1])) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VectorPath {
    public func clearing(_ pixels: [SIMD4<Float>], width: UInt32, by gap: Float, frame: packed_float3x2 = .identity) throws(RenderingError) -> [Self] {
        try VectorPenLine.made(from: [[self]]) { arena, path, storage, size, refusal in
            unsafe vector_paths_clear(path, vector_clearance(pixels: arena.buffer(pixels), count: pixels.count, width: width, frame: frame, gap: gap), storage, size, refusal)
        }.map(\.path)
    }

    public func blended(to other: Self, steps: UInt32, spacing: Float, starts: SIMD2<Float> = .zero, exponent: Float = 1) throws(RenderingError) -> [Self] {
        let blend = vector_path_blend(starts: starts, exponent: exponent, spacing: spacing, steps: steps)
        return try VectorPenLine.made(from: [[self], [other]]) { _, paths, storage, size, refusal in unsafe vector_paths_blend(paths, paths + 1, blend, storage, size, refusal) }.map(\.path)
    }

    public static func hatched(_ area: [Self], by hatches: [vector_hatch], rule: vector_fill_rule = .nonzero) throws(RenderingError) -> [Self] {
        try VectorPenLine.made(from: [area]) { _, area, storage, size, refusal in unsafe vector_paths_hatch(hatches, hatches.count, area, rule, storage, size, refusal) }.map(\.path)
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
        RecordArena.with { arena in
            let rows = strokes.map { stroke in vector_path(verb_count: 0, sample_count: UInt32(clamping: stroke.count), seed: 0) }
            let samples = strokes.flatMap(\.self)
            let recorded = unsafe vector_paths(
                paths: arena.buffer(rows), path_count: rows.count, verbs: nil, verb_count: 0, points: nil, point_count: 0, weights: nil, weight_count: 0, samples: arena.buffer(samples),
                sample_count: samples.count)
            return unsafe vector_hand_measured(self, recorded, smoothing)
        }
    }
}
