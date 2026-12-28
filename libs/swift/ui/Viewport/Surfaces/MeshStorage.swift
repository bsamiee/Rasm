@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import ViewportLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct MeshStorage: Sendable {
    enum Column: Sendable {
        case positions
        case triangles
        case normals
        case coordinates
        case slots
        case parts
        case colors
        case values
        case edges
        case sides
        case marks

        fileprivate var stride: Int {
            switch self {
            case .positions, .normals: MemoryLayout<packed_float3>.stride
            case .triangles, .slots, .parts, .sides, .marks: MemoryLayout<UInt32>.stride
            case .coordinates: MemoryLayout<SIMD2<Float>>.stride
            case .colors: MemoryLayout<SIMD4<Float16>>.stride
            case .values: MemoryLayout<Float>.stride
            case .edges: MemoryLayout<viewport_edge>.stride
            }
        }
    }

    let buffer: any MTLBuffer
    private let columns: [Column: (start: Int, count: Int)]

    init(_ counts: KeyValuePairs<Column, Int>, on device: any MTLDevice, label: String = "Viewport.Mesh") throws(RenderingError) {
        let held = counts.filter { _, count in count > 0 }
        let starts = held.reductions(0) { start, column in start + (column.value * column.key.stride + 15) / 16 * 16 }
        buffer = try device.buffer(of: SIMD4<Float>.self, count: max(1, starts[held.count] / 16), options: .storageModeShared, label: label)
        columns = Dictionary(uniqueKeysWithValues: zip(held, starts).map { column, start in (column.key, (start: start, count: column.value)) })
    }

    func count(of column: Column) -> Int { columns[column]?.count ?? 0 }

    func address(of column: Column, at row: Int = 0) -> UInt64 { columns[column].map { held in buffer.gpuAddress + UInt64(held.start + row * column.stride) } ?? 0 }

    // --- [ROWS]

    @unsafe func rows<Row: BitwiseCopyable>(_ column: Column, as _: Row.Type = Row.self) -> UnsafeMutableBufferPointer<Row> {
        switch columns[column] {
        case let held?: unsafe UnsafeMutableBufferPointer(start: buffer.contents().advanced(by: held.start).assumingMemoryBound(to: Row.self), count: held.count)
        case nil: unsafe UnsafeMutableBufferPointer(start: nil, count: 0)
        }
    }

    @unsafe func column<Row: BitwiseCopyable>(_ column: Column) -> UnsafePointer<Row>? { unsafe UnsafePointer(rows(column).baseAddress) }

    func write<Rows: Collection>(_ rows: Rows, to column: Column, at first: Int = 0) where Rows.Element: BitwiseCopyable {
        let held: UnsafeMutableBufferPointer<Rows.Element> = unsafe self.rows(column)
        _ = unsafe UnsafeMutableBufferPointer(rebasing: held[min(first, held.count)...]).initialize(fromContentsOf: rows)
    }
}

extension MTLBuffer {
    func write<Row: BitwiseCopyable>(_ rows: [Row], at first: Int) {
        let held = unsafe UnsafeMutableBufferPointer(start: contents().assumingMemoryBound(to: Row.self), count: length / MemoryLayout<Row>.stride)
        _ = unsafe UnsafeMutableBufferPointer(rebasing: held[first...]).initialize(fromContentsOf: rows)
    }
}
