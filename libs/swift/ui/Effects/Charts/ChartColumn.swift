public import ChartsLayout
internal import Darwin
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ChartNumber: BitwiseCopyable, Sendable {
    static var scalar: chart_scalar { get }
    var number: Double { get }
}

extension ChartNumber where Self: BinaryFloatingPoint { public var number: Double { Double(self) } }
extension ChartNumber where Self: BinaryInteger { public var number: Double { Double(self) } }

extension Float16: ChartNumber { public static let scalar = chart_scalar.float16 }
extension Float: ChartNumber { public static let scalar = chart_scalar.float32 }
extension Double: ChartNumber { public static let scalar = chart_scalar.float64 }
extension Int8: ChartNumber { public static let scalar = chart_scalar.int8 }
extension Int16: ChartNumber { public static let scalar = chart_scalar.int16 }
extension Int32: ChartNumber { public static let scalar = chart_scalar.int32 }
extension Int64: ChartNumber { public static let scalar = chart_scalar.int64 }
extension UInt8: ChartNumber { public static let scalar = chart_scalar.uint8 }
extension UInt16: ChartNumber { public static let scalar = chart_scalar.uint16 }
extension UInt32: ChartNumber { public static let scalar = chart_scalar.uint32 }
extension UInt64: ChartNumber { public static let scalar = chart_scalar.uint64 }

public struct ChartColumn: Sendable {
    private struct Memory: Sendable {
        let numbers: any MTLBuffer
        let offset: Int
        let size: Int
        let present: (buffer: any MTLBuffer, offset: Int)?
        let read: @Sendable (any MTLBuffer, Int) -> Double
    }

    public static let rows = Self(.row)

    public let count: Int?
    public private(set) var firstRow = 0
    private let record: chart_column
    private let memory: Memory?
    private var shift = 0.0

    private init(_ scalar: chart_scalar, shift: Double = 0) {
        (count, memory, self.shift) = (nil, nil, shift)
        record = chart_column(values: 0, present: 0, origin: .init(), number: 0, stride: 0, first: 0, capacity: 0, scalar: scalar, count: 0)
    }

    public static func number(_ value: Double) -> Self { Self(.constant, shift: value) }

    public init<Number: ChartNumber>(
        _ buffer: any MTLBuffer, of _: Number.Type, count: Int, offset: Int = 0, stride: Int = MemoryLayout<Number>.stride, first: Int = 0, capacity: Int = 0,
        present: (buffer: any MTLBuffer, offset: Int)? = nil, firstRow: Int = 0
    ) throws(RenderingError) {
        let indices = 0...Int(UInt32.max)
        try RenderingError.require(indices.contains(count) && indices.contains(first) && indices.contains(capacity) && indices.contains(stride) && stride > 0, .parameters)
        let rows = capacity == 0 ? first + count : capacity
        let size = MemoryLayout<Number>.size
        let isPlaced = indices.contains(rows) && (capacity == 0 || first < capacity && count <= capacity)
        let isHeld = (0...buffer.length).contains(offset) && (rows == 0 || size <= buffer.length - offset && rows - 1 <= (buffer.length - offset - size) / stride)
        let isMarked = present.map { bits in bits.offset >= 0 && (rows + 7) / 8 <= bits.buffer.length - bits.offset } ?? true
        try RenderingError.require(isPlaced && isHeld && isMarked, .parameters)
        (self.count, self.firstRow) = (count, firstRow)
        memory = Memory(numbers: buffer, offset: offset, size: size, present: present) { numbers, place in unsafe numbers.contents().loadUnaligned(fromByteOffset: place, as: Number.self).number }
        let bits: UInt64 = present.map { bits in bits.buffer.gpuAddress + UInt64(bits.offset) } ?? 0
        record = chart_column(
            values: buffer.gpuAddress + UInt64(offset), present: bits, origin: .init(), number: 0, stride: UInt32(stride),
            first: UInt32(first), capacity: UInt32(capacity), scalar: count == 0 ? .constant : Number.scalar, count: UInt32(count))
    }

    public init<Number: ChartNumber>(_ values: [Number], on device: any MTLDevice) throws(RenderingError) {
        try self.init(device.buffer(copying: values.span, label: "Chart.Column"), of: Number.self, count: values.count)
    }

    init<Record: BitwiseCopyable>(_ records: any MTLBuffer, member: PartialKeyPath<Record>, lane: Int = 0, count: Int) throws(RenderingError) {
        let place = MemoryLayout<Record>.place(of: member) + lane * MemoryLayout<Float>.stride
        try self.init(records, of: Float.self, count: count, offset: place, stride: MemoryLayout<Record>.stride)
    }

    public func shifted(by offset: Double) -> Self {
        var shifted = self
        shifted.shift += offset
        return shifted
    }

    var buffers: [any MTLBuffer] { [memory?.numbers, memory?.present?.buffer].compactMap(\.self) }

    func counted(from first: Int) -> Self { record.scalar == .row ? shifted(by: Double(first)) : self }

    func measured(from origin: Double = 0) -> chart_column {
        var measured = record
        let origin = origin - shift
        let high = Float(origin)
        (measured.origin, measured.number) = (SIMD2(high, Float(origin - Double(high))), count == 0 ? .nan : Float(-origin))
        return measured
    }
}

extension ChartColumn: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.shift == rhs.shift && lhs.firstRow == rhs.firstRow && (identical(lhs.record, rhs.record) || lhs.holdsNumbers(of: rhs))
    }

    private func holdsNumbers(of other: Self) -> Bool {
        var placed = other.record
        (placed.values, placed.present) = (record.values, record.present)
        let rows = record.capacity == 0 ? Int(record.first) + Int(record.count) : Int(record.capacity)
        switch (memory, other.memory) {
        case (let own?, let given?) where identical(record, placed):
            let isAlike = own.numbers.holds(given.numbers, at: own.offset, given.offset, bytes: rows == 0 ? 0 : (rows - 1) * Int(record.stride) + own.size)
            return switch (own.present, given.present) {
            case (let marks?, let others?): isAlike && marks.buffer.holds(others.buffer, at: marks.offset, others.offset, bytes: (rows + 7) / 8)
            case (nil, nil): isAlike
            case (nil, _), (_, nil): false
            }
        case (_, _): return false
        }
    }
}

public final class ChartSignal<Number: ChartNumber>: Sendable {
    private let storage: any MTLBuffer
    private let kept: Int
    private let capacity: Int
    private let written = Mutex(0)

    public init(keeping count: Int, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require(count > 0 && count <= Int(UInt32.max) / 2, .capacity(count, limit: Int(UInt32.max) / 2))
        (kept, capacity) = (count, 2 * count)
        storage = try device.buffer(of: Number.self, count: 2 * count, options: .storageModeShared, label: "Chart.Signal")
    }

    @discardableResult public func append(_ values: [Number]) throws(RenderingError) -> ChartColumn {
        let latest = values.suffix(kept)
        let total = written.withLock { written in
            let start = written + values.count - latest.count
            latest.enumerated().forEach { index, value in unsafe storage.contents().storeBytes(of: value, toByteOffset: (start + index) % capacity * MemoryLayout<Number>.stride, as: Number.self) }
            written += values.count
            return written
        }
        return try column(of: total)
    }

    public var column: ChartColumn { get throws(RenderingError) { try column(of: written.withLock(\.self)) } }

    private func column(of total: Int) throws(RenderingError) -> ChartColumn {
        let count = min(total, kept)
        return try ChartColumn(storage, of: Number.self, count: count, first: (total - count) % capacity, capacity: capacity, firstRow: total - count)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartColumn {
    public func number(at row: Int, on renderer: Renderer) async throws(RenderingError) -> Double? { try await reader(on: renderer)(row) }

    func reader(on renderer: Renderer) async throws(RenderingError) -> @Sendable (Int) -> Double? {
        let (record, shift, rows) = (record, shift, 0..<(count ?? 0))
        switch memory {
        case nil where record.scalar == .row: return { row in Double(row) + shift }
        case nil: return { _ in shift.isNaN ? nil : shift }
        case let memory?:
            let numbers = try await renderer.readable(memory.numbers)
            let marks: (any MTLBuffer)? =
                switch memory.present {
                case let bits?: try await renderer.readable(bits.buffer)
                case nil: nil
                }
            let (first, capacity, stride) = (Int(record.first), Int(record.capacity), Int(record.stride))
            let read: @Sendable (Int) -> Double? = { place in
                let isPresent = marks.map { bits in unsafe bits.contents().load(fromByteOffset: (memory.present?.offset ?? 0) + place / 8, as: UInt8.self) >> (place % 8) & 1 == 1 } ?? true
                let number = isPresent ? memory.read(numbers, memory.offset + place * stride) + shift : .nan
                return number.isNaN ? nil : number
            }
            return { row in rows.contains(row) ? read(capacity == 0 ? first + row : (first + row) % capacity) : nil }
        }
    }
}

extension MTLBuffer {
    fileprivate func holds(_ other: any MTLBuffer, at offset: Int, _ start: Int, bytes count: Int) -> Bool {
        let isReadable = storageMode == .shared && other.storageMode == .shared
        return isReadable && unsafe memcmp(contents() + offset, other.contents() + start, count) == 0
    }
}

extension Renderer {
    fileprivate func readable(_ buffer: any MTLBuffer) async throws(RenderingError) -> any MTLBuffer {
        switch buffer.storageMode {
        case .private:
            let copy = try device.buffer(of: UInt8.self, count: buffer.length, options: .storageModeShared, label: "Chart.Numbers")
            let ticket = try await offscreen.submit(label: "Chart.Numbers") { graph throws(RenderingError) in
                try graph.encode([Pass.copy(from: buffer, to: copy, size: buffer.length)], label: "Chart.Numbers")
            }
            _ = try await ticket.completion()
            return copy
        default: return buffer
        }
    }
}
