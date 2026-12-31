public import ChartsLayout
internal import Darwin
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ChartNumber: BitwiseCopyable, Comparable, Sendable {
    static var scalar: chart_scalar { get }
    var number: Double { get }
    func offset(from origin: Double) -> Double
}

extension ChartNumber where Self: BinaryFloatingPoint {
    public var number: Double { Double(self) }
    public func offset(from origin: Double) -> Double { Double(self) - origin }
}

extension ChartNumber where Self: BinaryInteger {
    public var number: Double { Double(self) }
    public func offset(from origin: Double) -> Double {
        let whole = origin.rounded(.towardZero)
        return abs(whole) < 0x1p100 ? Double(Int128(self) - Int128(whole)) - (origin - whole) : Double(self) - origin
    }
}

public struct ChartColumn: Sendable {
    fileprivate enum Source: Hashable, Sendable {
        case borrowed(revision: UInt64)
        case copied(UUID)
        case signal(UUID)
    }

    fileprivate struct Order: Sendable {
        var range: ClosedRange<Double>?
        var rise = -1
        private(set) var fall = -1
        private(set) var tie = -1
        private(set) var invalid = -1
        private(set) var subnormal = -1
        private var last: (row: Int, number: Double)?

        init(over range: ClosedRange<Double>? = nil, rise: Int = -1) { (self.range, self.rise) = (range, rise) }

        mutating func observe<Number: ChartNumber>(_ value: Number, at row: Int) {
            let number = value.number
            switch last ?? (row: -1, number: number) {
            case _ where !number.isFinite: invalid = row
            case let former:
                let normal = Number.scalar == .float16 ? Double(Float16.leastNormalMagnitude) : Double(Float.leastNormalMagnitude)
                let isUnclear = former.number == number && abs(number) >= 0x1p53
                rise = former.number < number || isUnclear ? former.row : rise
                fall = former.number > number || isUnclear ? former.row : fall
                tie = former.number == number ? max(former.row, tie) : tie
                subnormal = number != 0 && abs(number) < normal ? row : subnormal
                range = min(range?.lowerBound ?? number, number)...max(range?.upperBound ?? number, number)
                last = (row, number)
            }
        }
    }

    struct Projection: Sendable {
        let range: ClosedRange<Double>
        let isContinuous: Bool
        let rises: Bool
        let falls: Bool
        let isStrict: Bool

        var isSorted: Bool { rises || falls }
        var isUniform: Bool { isContinuous && rises && (isStrict || falls) }
    }

    private struct Memory: Sendable {
        let numbers: any MTLBuffer
        let offset: Int
        let present: (buffer: any MTLBuffer, offset: Int)?
        let read: @Sendable (any MTLBuffer, Int, Double) -> Double
        var source: Source
        var order: Order?

        var buffers: [any MTLBuffer] { [numbers, present?.buffer].compactMap(\.self) }
    }

    public static let rows = Self(.row)

    public var count: Int? { memory == nil ? nil : Int(record.count) }
    public private(set) var firstRow = 0
    private var record: chart_column
    private var memory: Memory?
    private var shift = 0.0

    private init(_ scalar: chart_scalar, shift: Double = 0) {
        (memory, self.shift) = (nil, shift)
        record = chart_column(values: 0, present: 0, origin: .init(), number: 0, stride: 0, first: 0, capacity: 0, scalar: scalar, count: 0)
    }

    public static func number(_ value: Double) -> Self { Self(.constant, shift: value) }

    public init<Number: ChartNumber>(
        _ buffer: any MTLBuffer, of _: Number.Type, count: Int, offset: Int = 0, stride: Int = MemoryLayout<Number>.stride, first: Int = 0, capacity: Int = 0,
        present: (buffer: any MTLBuffer, offset: Int)? = nil, firstRow: Int = 0, revision: UInt64 = 0
    ) throws(RenderingError) {
        let (indices, size) = (0...Int(UInt32.max), MemoryLayout<Number>.size)
        try RenderingError.require([count, first, capacity, stride].allSatisfy(indices.contains) && stride > 0 && firstRow >= 0 && Number.scalar.size == size, .parameters)
        try RenderingError.require(present.map { bits in bits.buffer.device === buffer.device } ?? true, .sameDevice)
        let rows = count == 0 ? 0 : capacity == 0 ? first + count : capacity
        let isPlaced = rows <= indices.upperBound + 1 && (capacity == 0 || first < capacity && count <= capacity)
        let isHeld = (0...buffer.length).contains(offset) && (rows == 0 || size <= buffer.length - offset && rows - 1 <= (buffer.length - offset - size) / stride)
        let isMarked = present.map { bits in bits.offset >= 0 && (rows + 7) / 8 <= bits.buffer.length - bits.offset } ?? true
        try RenderingError.require(isPlaced && isHeld && isMarked, .parameters)
        self.firstRow = firstRow
        let read: @Sendable (any MTLBuffer, Int, Double) -> Double = { numbers, place, origin in
            unsafe numbers.contents().loadUnaligned(fromByteOffset: place, as: Number.self).offset(from: origin)
        }
        memory = Memory(numbers: buffer, offset: offset, present: present, read: read, source: .borrowed(revision: revision))
        record = chart_column(
            values: buffer.gpuAddress + UInt64(offset), present: present.map { bits in bits.buffer.gpuAddress + UInt64(bits.offset) } ?? 0, origin: .init(), number: 0, stride: UInt32(stride),
            first: UInt32(first), capacity: UInt32(capacity), scalar: Number.scalar, count: UInt32(count))
    }

    public init<Number: ChartNumber>(_ values: [Number], on device: any MTLDevice) throws(RenderingError) {
        let order = values.enumerated().reduce(into: Order()) { order, entry in order.observe(entry.element, at: entry.offset) }
        self = try Self(device.buffer(copying: values.span, label: "Chart.Column"), of: Number.self, count: values.count).tracked(as: .copied(UUID()), in: order)
    }

    init<Record: BitwiseCopyable>(_ records: any MTLBuffer, member: PartialKeyPath<Record>, lane: Int = 0, count: Int, first: Int = 0) throws(RenderingError) {
        let (stride, start) = (MemoryLayout<Record>.stride, MemoryLayout<Record>.place(of: member))
        let place: Int = (start ?? stride) + lane * MemoryLayout<Float>.stride
        try RenderingError.require(lane >= 0 && place <= stride - MemoryLayout<Float>.stride, .absent, at: String(describing: member), stating: "A column reads a stored member")
        try self.init(records, of: Float.self, count: count, offset: place, stride: stride, first: first)
    }

    fileprivate func tracked(as source: Source, in order: Order) -> Self {
        var tracked = self
        tracked.memory?.source = source
        tracked.memory?.order = order
        return tracked
    }

    public func shifted(by offset: Double) -> Self {
        var shifted = self
        shifted.shift += offset
        return shifted
    }

    // --- [STORAGE]

    var buffers: [any MTLBuffer] { memory?.buffers ?? [] }

    var source: ComputeEffectSession.Identity {
        switch memory?.source {
        case .signal(let id): .init(id, shift)
        case let source: .init(source, record.values, record.present, record.scalar.rawValue, record.stride, record.first, record.count, record.capacity, firstRow, shift)
        }
    }

    var isLive: Bool {
        switch memory?.source {
        case .borrowed, .signal: true
        case .copied, nil: false
        }
    }

    func sliced(to rows: Range<Int>) -> Self {
        let held = count.map { rows.clamped(to: firstRow..<(firstRow + $0)) } ?? rows
        let first = memory == nil ? 0 : Int(record.first) + held.lowerBound - firstRow
        var slice = self
        (slice.record.first, slice.record.count) = (UInt32(record.capacity == 0 ? first : first % Int(record.capacity)), memory == nil ? 0 : UInt32(held.count))
        slice.firstRow = held.lowerBound
        return slice
    }

    // --- [PROJECTION]

    private func reference(from origin: Double) -> (base: Double, rest: Double) {
        let base = origin - shift
        let removed = origin - base
        return (record.scalar == .row ? -Int64(firstRow).offset(from: base) : base, (origin - (base + removed)) + (removed - shift))
    }

    func measured(from origin: Double = 0) -> chart_column {
        let (base, rest) = reference(from: origin)
        let high = Float(base)
        var measured = record
        measured.origin = SIMD2(high, Float((base - Double(high)) + rest))
        (measured.number, measured.scalar) = count == 0 ? (.nan, .constant) : (Float(-base), record.scalar)
        return measured
    }

    func projection(over count: Int, from origin: Double) -> Projection? {
        let ((base, rest), first, last) = (reference(from: origin), Int(record.first), Double(record.scalar == .row ? max(0, count - 1) : 0))
        let isSingle = record.scalar == .float32 || record.scalar == .float16
        let order = memory == nil ? Order(over: 0...last, rise: last == 0 ? -1 : 0) : memory?.order
        return order.flatMap { order in
            order.range.flatMap { range in
                let (low, high) = ((range.lowerBound - base) - rest, (range.upperBound - base) - rest)
                let isWhole = base.rounded() == base && rest == 0 && max(abs(low), abs(high)) <= 0x1p24
                let isExact = memory == nil ? isWhole : isSingle && base == 0 && rest == 0 && max(order.subnormal, order.tie) < first
                return low <= high && low.isFinite && high.isFinite
                    ? Projection(range: low...high, isContinuous: order.invalid < first, rises: order.fall < first, falls: order.rise < first, isStrict: isExact) : nil
            }
        }
    }
}

extension ChartColumn: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        let isPlaced = lhs.firstRow == rhs.firstRow && lhs.shift.bitPattern == rhs.shift.bitPattern
        return isPlaced && (lhs.memory?.source == rhs.memory?.source && identical(lhs.record, rhs.record) || lhs.repeats(rhs))
    }

    private func repeats(_ other: Self) -> Bool {
        let (stride, count) = (Int(record.stride), Int(record.count))
        return switch (memory?.source, other.memory?.source, memory?.numbers, other.memory?.numbers) {
        case (.copied, .copied, let own?, let given?) where record.scalar == other.record.scalar && record.count == other.record.count:
            unsafe memcmp(own.contents() + Int(record.first) * stride, given.contents() + Int(other.record.first) * stride, count * stride) == 0
        default: false
        }
    }
}

public final class ChartSignal<Number: ChartNumber>: Sendable {
    private struct State {
        var storage: any MTLBuffer
        var firstRow = 0
        var written = 0
        var order = ChartColumn.Order()
    }

    private let id = UUID()
    private let kept: Int
    private let state: Mutex<State>

    public init(keeping count: Int, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require(count: count, within: 1...Int(UInt32.max) / 2, at: "keeping", of: "rows a signal keeps")
        kept = count
        state = Mutex(State(storage: try Self.storage(for: count, on: device)))
    }

    private static func storage(for count: Int, on device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
        try device.buffer(of: Number.self, count: 2 * count, options: .storageModeShared, label: "Chart.Signal")
    }

    @discardableResult public func append(_ values: [Number]) throws(RenderingError) -> ChartColumn {
        try state.withLock { state throws(RenderingError) in
            let (stride, latest, written) = (MemoryLayout<Number>.stride, values.suffix(kept), state.written + values.count)
            let rows = max(written - kept, 0)..<written
            let isFull = written - state.firstRow > 2 * kept
            var next = isFull ? State(storage: try Self.storage(for: kept, on: state.storage.device), firstRow: rows.lowerBound) : state
            let (start, end) = (written - latest.count - next.firstRow, written - next.firstRow)
            let carried = isFull ? start : 0
            unsafe next.storage.contents().copyMemory(from: state.storage.contents() + min(rows.lowerBound - state.firstRow, 2 * kept) * stride, byteCount: carried * stride)
            latest.enumerated().forEach { index, value in unsafe next.storage.contents().storeBytes(of: value, toByteOffset: (start + index) * stride, as: Number.self) }
            (isFull ? 0..<end : start..<end).forEach { slot in
                next.order.observe(unsafe next.storage.contents().loadUnaligned(fromByteOffset: slot * stride, as: Number.self), at: slot)
            }
            next.written = written
            let column = try ChartColumn(next.storage, of: Number.self, count: rows.count, first: rows.lowerBound - next.firstRow, firstRow: rows.lowerBound)
            state = next
            return column.tracked(as: .signal(id), in: next.order)
        }
    }

    public var column: ChartColumn { get throws(RenderingError) { try append([]) } }
}

// --- [READING]

extension ChartColumn {
    public func number(at row: Int, on renderer: Renderer) async throws(RenderingError) -> Double? { try await reader(using: renderer.offscreenRing())(row) }

    func reader(using ring: @autoclosure () throws(RenderingError) -> FrameRing, from origin: Double = 0) async throws(RenderingError) -> @Sendable (Int) -> Double? {
        let (record, (base, rest)) = (record, reference(from: origin))
        switch memory {
        case nil where record.scalar == .row: return { row in Int64(row).offset(from: base) - rest }
        case nil: return { _ in base.isFinite ? -base : nil }
        case let memory?:
            let isPrivate = memory.buffers.contains { $0.storageMode == .private }
            let held = isPrivate ? try await ring().readable(memory.buffers) : memory.buffers
            let (first, capacity, stride, rows) = (Int(record.first), Int(record.capacity), Int(record.stride), 0..<Int(record.count))
            return { row in
                withExtendedLifetime(held) {
                    let slot = capacity == 0 ? first + row : (first + row) % capacity
                    let isPresent = memory.present.map { bits in rows.contains(row) && (unsafe held[1].contents().load(fromByteOffset: bits.offset + slot / 8, as: UInt8.self) >> (slot % 8) & 1 == 1) }
                    let number = (isPresent ?? rows.contains(row)) ? memory.read(held[0], memory.offset + slot * stride, base) - rest : .nan
                    return number.isFinite ? number : nil
                }
            }
        }
    }
}

extension FrameRing {
    fileprivate func readable(_ buffers: [any MTLBuffer]) async throws(RenderingError) -> [any MTLBuffer] {
        let copies = try buffers.map { source throws(RenderingError) -> any MTLBuffer in
            source.storageMode == .private ? try device.buffer(of: UInt8.self, count: source.length, options: .storageModeShared, label: "Chart.Numbers") : source
        }
        let passes = zip(buffers, copies).filter { source, copy in source !== copy }.map { source, copy in Pass.copy(from: source, to: copy, size: source.length) }
        let ticket = try await submit(label: "Chart.Numbers") { graph throws(RenderingError) in try graph.encode(passes, label: "Chart.Numbers") }
        _ = try await ticket.completion()
        return copies
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    fileprivate var size: Int {
        switch self {
        case .constant, .row: 0
        case .int8, .uint8: 1
        case .float16, .int16, .uint16: 2
        case .float32, .int32, .uint32: 4
        case .float64, .int64, .uint64: 8
        }
    }
}

extension Renderer? {
    func orShared() throws(RenderingError) -> Renderer {
        switch self {
        case let renderer?: renderer
        case nil: try Renderer.shared
        }
    }
}
