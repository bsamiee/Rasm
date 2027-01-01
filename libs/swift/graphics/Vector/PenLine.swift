internal import Algorithms
internal import Encoding
internal import MemberwiseInit
public import ParametersLayout
public import Rendering
internal import SchedulingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct VectorPenLine: Equatable, Sendable {
    public let path: VectorPath
    public let samples: [vector_pen_sample]
}

extension VectorPenLine {
    private static let headerSize = unsafe MemoryLayout<vector_paths>.size

    public static func fitted(to hand: [vector_pen_sample], by smoothing: vector_smoothing = .clean) throws(RenderingError) -> Self {
        try RenderingError.require(!hand.isEmpty, .parameters)
        var smoothing = smoothing
        let lines = try made { _, _, storage, size, refusal in unsafe vector_paths_fit(hand, hand.count, &smoothing, storage, size, refusal) }
        try RenderingError.require(lines.count == 1, .unavailable(.plan))
        return lines[0]
    }

    public static func drawn(_ paths: [VectorPath], by hand: vector_hand) throws(RenderingError) -> [Self] {
        var hand = hand
        return try made(from: paths) { _, paths, storage, size, refusal in unsafe vector_paths_draw_by_hand(paths, &hand, storage, size, refusal) }
    }

    public func sampling(every spacing: Float, _ field: (SIMD2<Float>) throws(RenderingError) -> SIMD4<Float>) throws(RenderingError) -> Self {
        try RenderingError.require(spacing.isFinite && samples.count <= vector_curve_limit && samples.allSatisfy(\.hasFiniteInput), .parameters)
        func steps(_ from: vector_pen_sample, _ to: vector_pen_sample) -> Double { max(1, ((Double(to.distance) - Double(from.distance)) / Double(spacing)).rounded(.up)) }
        let count = spacing > 0 ? samples.adjacentPairs().reduce(Double(samples.count)) { total, pair in total + (steps(pair.0, pair.1) - 1) } : Double(samples.count)
        try RenderingError.require(count <= Double(vector_curve_limit), .parameters)
        func read(_ sample: vector_pen_sample) throws(RenderingError) -> vector_pen_sample {
            var sample = sample
            sample.values = try field(sample.place)
            return sample
        }
        switch Int(count) {
        case samples.count: return try Self(path: path, samples: samples.map(read))
        default: break
        }
        var sampled: [vector_pen_sample] = []
        sampled.reserveCapacity(Int(count))
        sampled.append(try read(samples[0]))
        try samples.adjacentPairs().forEach { from, to throws(RenderingError) in
            let intervals = Int(steps(from, to))
            try (1..<intervals).forEach { index throws(RenderingError) in
                let share = Double(index) / Double(intervals)
                func blend(_ a: Float, _ b: Float) -> Float { Float((1 - share) * Double(a) + share * Double(b)) }
                func turn(_ a: Float, _ b: Float) -> Float { Float((Double(a) + share * (Double(b) - Double(a)).remainder(dividingBy: 2 * .pi)).remainder(dividingBy: 2 * .pi)) }
                let place = SIMD2(blend(from.place.x, to.place.x), blend(from.place.y, to.place.y))
                sampled.append(
                    vector_pen_sample(
                        place: place, distance: blend(from.distance, to.distance), pressure: blend(from.pressure, to.pressure), altitude: blend(from.altitude, to.altitude),
                        azimuth: turn(from.azimuth, to.azimuth), roll: turn(from.roll, to.roll), time: blend(from.time, to.time), values: try field(place)))
            }
            sampled.append(try read(to))
        }
        return Self(path: path, samples: sampled)
    }

    @safe static func made(
        from inputs: [VectorPath] = [], by write: (RecordArena, UnsafePointer<vector_paths>, UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>) -> Int
    ) throws(RenderingError) -> [Self] {
        try RecordArena.with { arena throws(RenderingError) in
            try unsafe VectorPath.withPaths(inputs, by: arena) { paths throws(RenderingError) in
                let needed = try unsafe RenderingError.written { refusal in unsafe write(arena, &paths, nil, 0, refusal) }
                try RenderingError.require(needed >= headerSize, .unavailable(.plan))
                let storage = unsafe arena.room(needed)
                let written = try unsafe RenderingError.written { refusal in unsafe write(arena, &paths, storage, needed, refusal) }
                try RenderingError.require(written == needed, .unavailable(.plan))
                return try unsafe lines(in: storage, bytes: written)
            }
        }
    }

    @unsafe private static func lines(in storage: UnsafeMutableRawPointer, bytes: Int) throws(RenderingError) -> [Self] {
        let made = unsafe storage.load(as: vector_paths.self)
        var offset = headerSize
        func rows<Row>(_ first: UnsafePointer<Row>?, _ count: Int) throws(RenderingError) -> UnsafeBufferPointer<Row> {
            let address = UInt(bitPattern: first)
            let expected = count == 0 ? 0 : UInt(bitPattern: storage) + UInt(offset)
            let stride = MemoryLayout<Row>.stride
            try RenderingError.require(address == expected && address.isMultiple(of: UInt(MemoryLayout<Row>.alignment)) && count >= 0 && count <= (bytes - offset) / stride, .unavailable(.plan))
            offset += count * stride
            return unsafe UnsafeBufferPointer(start: first, count: count)
        }
        let points = try unsafe rows(made.points, made.point_count)
        let paths = try unsafe rows(made.paths, made.path_count)
        let weights = try unsafe rows(made.weights, made.weight_count)
        let samples = try unsafe rows(made.samples, made.sample_count)
        let verbs = try unsafe rows(made.verbs, made.verb_count)
        try RenderingError.require(offset == bytes, .unavailable(.plan))
        var first = 0
        let lines = try unsafe VectorPath.paths(paths.span, verbs: verbs.span, points: points.span, weights: weights.span) { path, _, count throws(RenderingError) in
            try unsafe Self(path: path, samples: samples.span.take(count, at: &first))
        }
        try RenderingError.require(first == samples.count, .unavailable(.plan))
        return lines
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension vector_pen_sample { var hasFiniteInput: Bool { place.isFinite && distance.isFinite && pressure.isFinite && altitude.isFinite && azimuth.isFinite && roll.isFinite && time.isFinite } }

extension VectorPath {
    public func clearing(_ pixels: [SIMD4<Float>], width: UInt32, by gap: Float, frame: packed_float3x2 = .identity) throws(RenderingError) -> [Self] {
        try pixels.withUnsafeBufferPointer { pixels throws(RenderingError) in
            let clearance = unsafe vector_clearance(pixels: pixels.isEmpty ? nil : pixels.baseAddress, count: pixels.count, width: width, frame: frame, gap: gap)
            return try VectorPenLine.made(from: [self]) { _, path, storage, size, refusal in unsafe vector_paths_clear(path, clearance, storage, size, refusal) }.map(\.path)
        }
    }

    public func blended(to other: Self, steps: UInt32, spacing: Float, starts: SIMD2<Float> = .zero, exponent: Float = 1) throws(RenderingError) -> [Self] {
        let blend = vector_path_blend(starts: starts, exponent: exponent, spacing: spacing, steps: steps)
        return try unsafe withPaths { start throws(RenderingError) in
            try VectorPenLine.made(from: [other]) { _, end, storage, size, refusal in unsafe vector_paths_blend(&start, end, blend, storage, size, refusal) }.map(\.path)
        }
    }

    public static func hatched(_ area: [Self], by hatches: [vector_hatch], rule: vector_fill_rule = .nonzero) throws(RenderingError) -> [Self] {
        try hatches.withUnsafeBufferPointer { families throws(RenderingError) in
            try VectorPenLine.made(from: area) { _, area, storage, size, refusal in
                unsafe vector_paths_hatch(families.isEmpty ? nil : families.baseAddress, families.count, area, rule, storage, size, refusal)
            }.map(\.path)
        }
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
        let rows = try strokes.map { stroke throws(RenderingError) in vector_path(verb_count: 0, sample_count: try UInt32(rows: stroke.count), seed: 0) }
        @unsafe func measure(_ paths: UnsafePointer<vector_path>, _ samples: UnsafePointer<vector_pen_sample>?, _ count: Int) -> Self {
            let recorded = unsafe vector_paths(
                paths: rows.isEmpty ? nil : paths, path_count: rows.count, verbs: nil, verb_count: 0, points: nil, point_count: 0, weights: nil, weight_count: 0, samples: count == 0 ? nil : samples,
                sample_count: count)
            return unsafe vector_hand_measured(self, recorded, smoothing)
        }
        return switch strokes.count {
        case 1: unsafe measure(rows, strokes[0], strokes[0].count)
        default:
            try RecordArena.with { arena throws(RenderingError) in
                let samples = try unsafe arena.column(strokes, \.self)
                return unsafe measure(rows, samples.baseAddress, samples.count)
            }
        }
    }
}
