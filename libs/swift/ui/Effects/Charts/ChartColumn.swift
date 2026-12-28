public import ChartsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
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

extension chart_scalar {
    fileprivate var type: (any ChartNumber.Type)? {
        switch self {
        case .constant, .row: nil
        case .float16: Float16.self
        case .float32: Float.self
        case .float64: Double.self
        case .int8: Int8.self
        case .int16: Int16.self
        case .int32: Int32.self
        case .int64: Int64.self
        case .uint8: UInt8.self
        case .uint16: UInt16.self
        case .uint32: UInt32.self
        case .uint64: UInt64.self
        }
    }
}

public struct ChartColumn: Sendable {
    private struct Memory: Sendable {
        let numbers: any MTLBuffer
        let offset: Int
        let present: (buffer: any MTLBuffer, offset: Int)?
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

    public init(
        _ buffer: any MTLBuffer, of scalar: chart_scalar, count: Int, offset: Int = 0, stride: Int, first: Int = 0, capacity: Int = 0, present: (buffer: any MTLBuffer, offset: Int)? = nil,
        firstRow: Int = 0
    ) throws(RenderingError) {
        let rows = max(count, capacity)
        let isHeld = offset >= 0 && stride > 0 && rows <= Int(UInt32.max) && offset <= buffer.length && rows <= (buffer.length - offset) / stride
        let isMarked = present.map { bits in bits.offset >= 0 && rows <= (bits.buffer.length - bits.offset) * 8 } ?? true
        try RenderingError.require(count >= 0 && isHeld && isMarked && (capacity == 0 || (0..<capacity).contains(first) && count <= capacity), .parameters)
        (self.count, self.firstRow, memory) = (count, firstRow, Memory(numbers: buffer, offset: offset, present: present))
        record = chart_column(
            values: buffer.gpuAddress + UInt64(offset), present: present.map { bits in bits.buffer.gpuAddress + UInt64(bits.offset) } ?? 0, origin: .init(), number: 0, stride: UInt32(stride),
            first: UInt32(first), capacity: UInt32(capacity), scalar: count == 0 ? .constant : scalar, count: UInt32(count))
    }

    public init<Number: ChartNumber>(_ values: [Number], on device: any MTLDevice) throws(RenderingError) {
        let buffer = try device.buffer(copying: values.span, label: "Chart.Column")
        try self.init(buffer, of: Number.scalar, count: values.count, stride: MemoryLayout<Number>.stride)
    }

    public func shifted(by offset: Double) -> Self {
        var shifted = self
        shifted.shift += offset
        return shifted
    }

    var buffers: [any MTLBuffer] { [memory?.numbers, memory?.present?.buffer].compactMap(\.self) }

    func counted(from first: Int) -> Self { record.scalar == .row ? shifted(by: Double(first)) : self }

    func counted(along others: Self...) -> Self { counted(from: others.lazy.map(\.firstRow).max() ?? 0) }

    func measured(from origin: Double) -> chart_column {
        var measured = record
        let origin = origin - shift
        let high = Float(origin)
        (measured.origin, measured.number) = (SIMD2(high, Float(origin - Double(high))), count == 0 ? .nan : Float(-origin))
        return measured
    }
}

extension ChartColumn: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.count == rhs.count && lhs.shift == rhs.shift && lhs.firstRow == rhs.firstRow && identical(lhs.record, rhs.record) && lhs.buffers.elementsEqual(rhs.buffers, by: ===)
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
        return try ChartColumn(
            storage, of: Number.scalar, count: count, stride: MemoryLayout<Number>.stride, first: (total - count) % capacity, capacity: capacity, firstRow: total - count)
    }
}

// --- [READING] -------------------------------------------------------------------------

extension ChartColumn {
    public func number(at row: Int, on renderer: Renderer) async throws(RenderingError) -> Double? {
        func read(_ number: (some ChartNumber).Type, from memory: Memory) async throws(RenderingError) -> Double? {
            let place = record.capacity == 0 ? row : (Int(record.first) + row) % Int(record.capacity)
            let isPresent =
                switch memory.present {
                case let bits?: try await renderer.value(UInt8.self, in: bits.buffer, at: bits.offset + place / 8) >> (place % 8) & 1 == 1
                case nil: true
                }
            let value = try await renderer.value(number, in: memory.numbers, at: memory.offset + place * Int(record.stride)).number
            return isPresent && !value.isNaN ? value + shift : nil
        }
        return switch (record.scalar.type, memory) {
        case (let number?, let memory?): try await 0..<(count ?? 0) ~= row ? read(number, from: memory) : nil
        case (nil, _), (_, nil): record.scalar == .row ? Double(row) + shift : shift.isNaN ? nil : shift
        }
    }

    func row(nearest value: Double, of count: Int, on renderer: Renderer) async throws(RenderingError) -> Int? {
        func half(_ rows: Range<Int>) async throws(RenderingError) -> Range<Int> {
            let middle = rows.lowerBound + rows.count / 2
            return (try await number(at: middle, on: renderer) ?? .infinity) < value ? middle + 1..<rows.upperBound : rows.lowerBound..<middle
        }
        func beyond(_ rows: Range<Int>) async throws(RenderingError) -> Int { try await rows.isEmpty ? rows.lowerBound : beyond(half(rows)) }
        let after = try await beyond(0..<count)
        let (before, held) = (after - 1, 0..<count)
        let (low, high) = (try await number(at: before, on: renderer) ?? -.infinity, try await number(at: after, on: renderer) ?? .infinity)
        return switch (held.contains(before), held.contains(after)) {
        case (false, false): nil
        case (true, false): before
        case (false, true): after
        case (true, true): value - low < high - value ? before : after
        }
    }
}

extension Renderer {
    fileprivate func value<Value: BitwiseCopyable>(_: Value.Type, in buffer: any MTLBuffer, at offset: Int) async throws(RenderingError) -> Value {
        switch buffer.storageMode {
        case .private:
            let word = MemoryLayout<UInt32>.stride
            let start = offset / word * word
            let end = min((offset + MemoryLayout<Value>.stride + word - 1) / word * word, buffer.length)
            let copy = try device.buffer(of: UInt8.self, count: end - start, options: .storageModeShared, label: "Chart.Number")
            let ticket = try await offscreen.submit(label: "Chart.Number") { graph throws(RenderingError) in
                try graph.encode([Pass.copy(from: buffer, to: copy, size: end - start, sourceOffset: start)], label: "Chart.Number")
            }
            _ = try await ticket.completion()
            return unsafe copy.contents().loadUnaligned(fromByteOffset: offset - start, as: Value.self)
        default: return unsafe buffer.contents().loadUnaligned(fromByteOffset: offset, as: Value.self)
        }
    }
}

// --- [CHANNELS] ------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ChartChannel: Equatable, Sendable {
    @Init(label: "_") public var column: ChartColumn
    public var scale: value_scale = value_scale(from: 0, to: 1)
    public var stops: [ColorScale.Stop] = []
    public var blend: field_blend = .linear

    public static func number(_ value: Double) -> Self { Self(.number(value)) }

    public static func color(_ color: SIMD4<Float>) -> Self { Self(.number(0), stops: [ColorScale.Stop(share: 0, color: color)]) }

    public static func colors(_ column: ChartColumn, on scale: ColorScale) -> Self {
        Self(
            column, scale: scale.scale, stops: scale.stops.map { stop in ColorScale.Stop(share: stop.share, color: SIMD4(stop.color.lowHalf, SIMD2(stop.color.z, stop.color.w * scale.opacity))) },
            blend: scale.blend)
    }

    public static func colors(_ column: ChartColumn, of categories: [SIMD4<Float>]) -> Self {
        let last = Float(max(categories.count - 1, 1))
        return Self(column, scale: value_scale(from: 0, to: last), stops: categories.enumerated().map { index, color in ColorScale.Stop(share: Float(index) / last, color: color) })
    }

    public static func area(_ column: ChartColumn, over values: ClosedRange<Float>, radius: Float) -> Self {
        var scale = value_scale(from: values.lowerBound, to: values.upperBound)
        (scale.transfer, scale.strength) = (.power, 0.5)
        return Self(column, scale: scale, stops: [ColorScale.Stop(share: 0, color: .zero), ColorScale.Stop(share: 1, color: SIMD4(repeating: radius))])
    }
}
