internal import Algorithms
internal import Darwin
public import Rendering
internal import SchedulingLayout
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct VectorPenLine: Equatable, Sendable {
    public let path: VectorPath
    public let samples: [vector_pen_sample]
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VectorPenLine {
    public static func fitted(to hand: [vector_pen_sample], by smoothing: vector_smoothing = .clean) throws(RenderingError) -> Self {
        try made { storage, size, refusal in
            withUnsafePointer(to: smoothing) { smoothing in
                hand.withUnsafeBufferPointer { hand in
                    unsafe hand.baseAddress.map { first in unsafe vector_paths_fit(first, hand.count, smoothing, storage, size, refusal) } ?? 0
                }
            }
        }[0]
    }

    public static func drawn(_ paths: [VectorPath], by hand: vector_hand) throws(RenderingError) -> [Self] {
        let arena = RecordArena()
        defer { withExtendedLifetime(arena) {} }
        return try made { storage, size, refusal in
            unsafe withUnsafePointer(to: VectorPath.lent(paths, by: arena)) { paths in
                withUnsafePointer(to: hand) { hand in unsafe vector_paths_draw_by_hand(paths, hand, storage, size, refusal) }
            }
        }
    }

    @safe fileprivate static func made(_ write: (UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<scheduling_refusal>) -> Int) throws(RenderingError) -> [Self] {
        var refusal = unsafe scheduling_refusal()
        let storage = unsafe UnsafeMutableRawBufferPointer.allocate(byteCount: max(write(nil, 0, &refusal), 1), alignment: RecordArena.alignment)
        defer { unsafe storage.deallocate() }
        switch unsafe write(storage.baseAddress, storage.count, &refusal) {
        case 0: throw unsafe RenderingError(refusal)
        default: return unsafe lines(in: storage.load(as: vector_paths.self))
        }
    }

    @unsafe private static func lines(in made: vector_paths) -> [Self] {
        func rows<Row: BitwiseCopyable>(_ first: UnsafePointer<Row>?, _ count: Int) -> [Row] {
            unsafe Array(unsafeUninitializedCapacity: count) { room, filled in
                filled = unsafe first == nil ? 0 : count
                unsafe room.baseAddress.map { room in unsafe UnsafeMutableRawPointer(room).copyMemory(from: UnsafeRawPointer(first.unsafelyUnwrapped), byteCount: filled * MemoryLayout<Row>.stride) }
            }
        }
        let paths = unsafe rows(made.paths, made.path_count)
        let outlines = unsafe VectorPath.paths(paths, verbs: rows(made.verbs, made.verb_count), points: rows(made.points, made.point_count), weights: rows(made.weights, made.weight_count))
        let samples = unsafe rows(made.samples, made.sample_count)
        let ends = paths.map { path in Int(path.sample_count) }.reductions(0, +)
        return zip(outlines, zip(ends, ends.dropFirst())).map { path, own in Self(path: path, samples: Array(samples[own.0..<own.1])) }
    }
}

extension VectorPath {
    public static func hatched(_ area: [Self], by hatches: [vector_hatch], rule: vector_fill_rule = .nonzero) throws(RenderingError) -> [Self] {
        let arena = RecordArena()
        defer { withExtendedLifetime(arena) {} }
        return try VectorPenLine.made { storage, size, refusal in
            unsafe withUnsafePointer(to: lent(area, by: arena)) { area in unsafe vector_paths_hatch(arena.list(hatches), hatches.count, area, rule, storage, size, refusal) }
        }.map(\.path)
    }
}

extension vector_hatch {
    public var widths: [VectorStrokeStyle.Width] {
        let isLoose = family.dashes == 0 && family.marks.length > 0
        let rows = unsafe [vector_width](unsafeUninitializedCapacity: Int(vector_marks_width_count)) { rows, count in
            unsafe vector_marks_widths(family.marks, rows.baseAddress.unsafelyUnwrapped)
            count = rows.count
        }
        return isLoose ? rows.map { row in VectorStrokeStyle.Width(position: row.position, left: row.left, right: row.right) } : []
    }
}

extension vector_hand {
    public func measured(from strokes: [[vector_pen_sample]], by smoothing: vector_smoothing = .clean) -> Self {
        let arena = RecordArena()
        defer { withExtendedLifetime(arena) {} }
        let samples = strokes.flatMap(\.self)
        let rows = strokes.map { stroke in vector_path(verb_count: 0, sample_count: UInt32(stroke.count), seed: 0) }
        let recorded = unsafe vector_paths(
            paths: arena.list(rows), path_count: rows.count, verbs: nil, verb_count: 0, points: nil, point_count: 0, weights: nil, weight_count: 0, samples: arena.list(samples),
            sample_count: samples.count)
        return unsafe vector_hand_measured(self, recorded, smoothing)
    }
}

extension VectorLine {
    public init(_ line: VectorPenLine, width: Float, color: SIMD4<Float>, medium: vector_medium? = nil, pressed: (SIMD2<Float>) -> Float = { _ in 1 }) {
        let leans = line.samples.map { sample -> SIMD2<Float> in
            let across: Float = cos(sample.altitude)
            return across * SIMD2<Float>(cos(sample.azimuth), sin(sample.azimuth))
        }
        let leaned = leans.reduce(SIMD2<Float>.zero) { sum, lean in sum + lean }
        self.init(
            line.samples.map { sample in Point(sample.place, width: sample.pressure * pressed(sample.place)) }, stroke: VectorStroke(width: width), color: color, medium: medium,
            lean: leaned / Float(max(leans.count, 1)))
    }
}
