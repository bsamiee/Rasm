internal import Algorithms
internal import Containers
internal import Encoding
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
    private static let headerSize = unsafe MemoryLayout<vector_paths>.size

    public static func fitted(to hand: [vector_pen_sample], by smoothing: vector_smoothing = .clean) throws(RenderingError) -> Self {
        try RenderingError.require(!hand.isEmpty, .parameters)
        let lines = try made { arena, _, storage, size, refusal in unsafe vector_paths_fit(hand, hand.count, arena.value(smoothing), storage, size, refusal) }
        try RenderingError.require(lines.count == 1, .unavailable(.plan))
        return lines[0]
    }

    public static func drawn(_ paths: [VectorPath], by hand: vector_hand) throws(RenderingError) -> [Self] {
        try made(from: [paths]) { arena, paths, storage, size, refusal in unsafe vector_paths_draw_by_hand(paths, arena.value(hand), storage, size, refusal) }
    }

    public func sampling(every spacing: Float, _ field: (SIMD2<Float>) -> SIMD4<Float>) throws(RenderingError) -> Self {
        try RenderingError.require(spacing.isFinite && samples.allSatisfy { sample in sample.distance.isFinite && sample.place.isFinite }, .parameters)
        func steps(_ from: vector_pen_sample, _ to: vector_pen_sample) -> Double { spacing > 0 ? max(1, ((Double(to.distance) - Double(from.distance)) / Double(spacing)).rounded(.up)) : 1 }
        let count = samples.adjacentPairs().reduce(samples.isEmpty ? 0.0 : 1.0) { count, pair in count + steps(pair.0, pair.1) }
        try RenderingError.require(count <= Double(vector_curve_limit), .parameters)
        func read(_ sample: vector_pen_sample) -> vector_pen_sample { sample.with { row in row.values = field(row.place) } }
        var rows: [vector_pen_sample] = []
        rows.reserveCapacity(Int(count))
        samples.adjacentPairs().forEach { from, to in
            let intervals = Int(steps(from, to))
            rows.append(read(from))
            (1..<intervals).forEach { index in
                let t = Double(index) / Double(intervals)
                func blend(_ a: Float, _ b: Float) -> Float { Float((1 - t) * Double(a) + t * Double(b)) }
                func turn(_ a: Float, _ b: Float) -> Float { Float((Double(a) + t * (Double(b) - Double(a)).remainder(dividingBy: 2 * .pi)).remainder(dividingBy: 2 * .pi)) }
                let place = SIMD2(blend(from.place.x, to.place.x), blend(from.place.y, to.place.y))
                rows.append(
                    vector_pen_sample(
                        place: place, distance: blend(from.distance, to.distance), pressure: blend(from.pressure, to.pressure), altitude: blend(from.altitude, to.altitude),
                        azimuth: turn(from.azimuth, to.azimuth), roll: turn(from.roll, to.roll), time: blend(from.time, to.time), values: field(place)))
            }
        }
        rows.append(contentsOf: samples.suffix(1).map(read))
        return Self(path: path, samples: rows)
    }

    @safe static func made(
        from inputs: [[VectorPath]] = [], by write: (RecordArena, UnsafePointer<vector_paths>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>) -> Int
    ) throws(RenderingError) -> [Self] {
        try RecordArena.with { arena throws(RenderingError) in
            let paths = try unsafe arena.copy(inputs.map { input throws(RenderingError) in try unsafe VectorPath.lent(input, by: arena) })
            let needed = try unsafe RenderingError.written { refusal in unsafe write(arena, paths, nil, 0, refusal) }
            try RenderingError.require(needed >= headerSize, .unavailable(.plan))
            let storage = unsafe arena.room(needed)
            let written = try unsafe RenderingError.written { refusal in unsafe write(arena, paths, storage, needed, refusal) }
            try RenderingError.require((headerSize...needed).contains(written), .unavailable(.plan))
            return try unsafe lines(in: storage, bytes: written)
        }
    }

    @unsafe private static func lines(in storage: UnsafeMutableRawPointer, bytes: Int) throws(RenderingError) -> [Self] {
        let made = unsafe storage.load(as: vector_paths.self)
        func rows<Row>(_ first: UnsafePointer<Row>?, _ count: Int) throws(RenderingError) -> UnsafeBufferPointer<Row> {
            let address = UInt(bitPattern: first)
            let offset = address &- UInt(bitPattern: storage)
            let aligned = address.isMultiple(of: UInt(MemoryLayout<Row>.alignment))
            let inside = offset >= headerSize && offset <= bytes && count > 0 && count <= (bytes - Int(offset)) / MemoryLayout<Row>.stride
            try RenderingError.require(count == 0 || (aligned && inside), .unavailable(.plan))
            return unsafe UnsafeBufferPointer(start: count == 0 ? nil : first, count: count)
        }
        let paths = try unsafe rows(made.paths, made.path_count)
        let verbs = try unsafe rows(made.verbs, made.verb_count)
        let points = try unsafe rows(made.points, made.point_count)
        let weights = try unsafe rows(made.weights, made.weight_count)
        let samples = try unsafe rows(made.samples, made.sample_count)
        let outlines = try unsafe VectorPath.paths(paths.span, verbs: verbs.span, points: points.span, weights: weights.span)
        var first = 0
        let lines = try outlines.enumerated().map { index, path throws(RenderingError) in
            let count = unsafe Int(paths[index].sample_count)
            return try unsafe Self(path: path, samples: samples.span.take(count, at: &first))
        }
        try RenderingError.require(first == samples.count, .unavailable(.plan))
        return lines
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VectorPath {
    public func clearing(_ pixels: [SIMD4<Float>], width: UInt32, by gap: Float, frame: packed_float3x2 = .identity) throws(RenderingError) -> [Self] {
        try RenderingError.require(width > 0 && !pixels.isEmpty && pixels.count.isMultiple(of: Int(width)), .parameters)
        return try VectorPenLine.made(from: [[self]]) { arena, path, storage, size, refusal in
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
        return unsafe isLoose
            ? [vector_station](unsafeUninitializedCapacity: Int(vector_marks_station_count)) { rows, count in
                unsafe vector_marks_stations(family.marks, rows.baseAddress.unsafelyUnwrapped)
                count = rows.count
            } : []
    }
}

extension vector_hand {
    public func measured(from strokes: [[vector_pen_sample]], by smoothing: vector_smoothing = .clean) throws(RenderingError) -> Self {
        try RecordArena.with { arena throws(RenderingError) in
            let rows = try strokes.map { stroke throws(RenderingError) in vector_path(verb_count: 0, sample_count: try UInt32(rows: stroke.count), seed: 0) }
            let samples = try unsafe arena.column(strokes, \.self)
            let recorded = unsafe vector_paths(
                paths: arena.buffer(rows), path_count: rows.count, verbs: nil, verb_count: 0, points: nil, point_count: 0, weights: nil, weight_count: 0, samples: samples.baseAddress,
                sample_count: samples.count)
            return unsafe vector_hand_measured(self, recorded, smoothing)
        }
    }
}
