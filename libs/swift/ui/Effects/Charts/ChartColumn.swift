public import ChartsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ChartNumber: BitwiseCopyable, Sendable { static var scalar: chart_scalar { get } }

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
    public static let rows = Self(record: chart_column(values: 0, present: 0, origin: .init(), number: 0, stride: 0, first: 0, capacity: 0, scalar: .row, count: 0), buffers: [], count: nil)

    public let count: Int?
    let buffers: [any MTLBuffer]
    private let record: chart_column
    private var shift = 0.0

    private init(record: chart_column, buffers: [any MTLBuffer], count: Int?) { (self.record, self.buffers, self.count) = (record, buffers, count) }

    public static func number(_ value: Float) -> Self { Self(record: chart_column(value), buffers: [], count: nil) }

    public init(
        _ buffer: any MTLBuffer, of scalar: chart_scalar, count: Int, offset: Int = 0, stride: Int, first: Int = 0, capacity: Int = 0, present: (buffer: any MTLBuffer, offset: Int)? = nil
    ) throws(RenderingError) {
        let rows = max(count, capacity)
        let isHeld = offset >= 0 && stride > 0 && rows <= Int(UInt32.max) && offset <= buffer.length && rows <= (buffer.length - offset) / stride
        let isMarked = present.map { bits in bits.offset >= 0 && rows <= (bits.buffer.length - bits.offset) * 8 } ?? true
        try RenderingError.require(count >= 0 && isHeld && isMarked && (capacity == 0 || (0..<capacity).contains(first) && count <= capacity), .parameters)
        var record = count == 0 ? chart_column(.nan) : chart_column(buffer, offset: offset, stride: stride, scalar: scalar)
        (record.first, record.capacity, record.count) = (UInt32(first), UInt32(capacity), UInt32(count))
        record.present = present.map { bits in bits.buffer.gpuAddress + UInt64(bits.offset) } ?? 0
        self.init(record: record, buffers: [buffer] + [present?.buffer].compactMap(\.self), count: count)
    }

    public init<Number: ChartNumber>(_ values: [Number], on device: any MTLDevice) throws(RenderingError) {
        let buffer = try values.isEmpty ? device.buffer(of: Number.self, count: 1, label: "Chart.Column") : device.buffer(copying: values.span, label: "Chart.Column")
        try self.init(buffer, of: Number.scalar, count: values.count, stride: MemoryLayout<Number>.stride)
    }

    public func shifted(by offset: Double) -> Self {
        var shifted = self
        shifted.shift += offset
        return shifted
    }

    func measured(from origin: Double) -> chart_column {
        var measured = record
        let origin = origin - shift
        let high = Float(origin)
        measured.origin = SIMD2(high, Float(origin - Double(high)))
        return measured
    }
}

extension ChartColumn: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.count == rhs.count && lhs.shift == rhs.shift && identical(lhs.record, rhs.record) && lhs.buffers.elementsEqual(rhs.buffers, by: ===) }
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
        return try ChartColumn(storage, of: Number.scalar, count: count, stride: MemoryLayout<Number>.stride, first: (total - count) % capacity, capacity: capacity)
    }
}

// --- [CHANNELS] ------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ChartChannel: Equatable, Sendable {
    @Init(label: "_") public var column: ChartColumn
    public var scale: value_scale = value_scale(from: 0, to: 1)
    public var stops: [ColorScale.Stop] = []
    public var blend: field_blend = .linear

    public static func number(_ value: Float) -> Self { Self(.number(value)) }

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
