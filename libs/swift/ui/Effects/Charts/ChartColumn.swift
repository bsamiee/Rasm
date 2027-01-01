internal import Algorithms
public import ChartsLayout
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
        switch (Int128(exactly: self), Int128(exactly: whole)) {
        case (let value?, let base?):
            let (delta, overflow) = value.subtractingReportingOverflow(base)
            return overflow ? Double(self) - origin : Double(delta) - (origin - whole)
        default: return Double(self) - origin
        }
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
        private(set) var fractional = -1
        private var last: (row: Int, number: Double)?

        init(over range: ClosedRange<Double>? = nil, rise: Int = -1) { (self.range, self.rise) = (range, rise) }

        init<Number: ChartNumber>(_ values: [Number], startingAt first: Int = 0) { values.enumerated().forEach { index, value in observe(value, at: first + index) } }

        mutating func observe<Number: ChartNumber>(_ value: Number, at row: Int, retaining retain: (Number) -> Void = { _ in }) {
            let number = value.number
            switch last ?? (row: -1, number: number) {
            case _ where !number.isFinite: invalid = row
            case let former:
                let normal = Number.scalar == .float16 ? Double(Float16.leastNormalMagnitude) : Double(Float.leastNormalMagnitude)
                let isUnclear = former.number == number && abs(number) >= 0x1p53
                rise = former.number < number || isUnclear ? former.row : rise
                fall = former.number > number || isUnclear ? former.row : fall
                tie = former.number == number ? max(former.row, tie) : tie
                fractional = number.rounded() == number ? fractional : row
                subnormal = number != 0 && abs(number) < normal ? row : subnormal
                range = min(range?.lowerBound ?? number, number)...max(range?.upperBound ?? number, number)
                last = (row, number)
                retain(value)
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

        var buffers: [any MTLBuffer] { present.map { bits in bits.buffer === numbers ? [numbers] : [numbers, bits.buffer] } ?? [numbers] }
    }

    public static let rows = Self(.row)

    public private(set) var firstRow = 0
    private var record: chart_column
    private var memory: Memory?
    private var shift = 0.0

    public init<Number: ChartNumber>(
        _ buffer: any MTLBuffer, of _: Number.Type, count: Int, offset: Int = 0, stride: Int = MemoryLayout<Number>.stride, first: Int = 0, capacity: Int = 0,
        present: (buffer: any MTLBuffer, offset: Int)? = nil, firstRow: Int = 0, revision: UInt64 = 0
    ) throws(RenderingError) {
        let (indices, size) = (0...Int(UInt32.max), MemoryLayout<Number>.size)
        try RenderingError.require(
            [count, first, capacity, stride].allSatisfy(indices.contains) && stride > 0 && firstRow >= 0 && count <= Int.max - firstRow && size > 0 && Number.scalar.size == size, .parameters)
        try RenderingError.require(present.map { bits in bits.buffer.device === buffer.device } ?? true, .sameDevice)
        let rows = count == 0 ? 0 : capacity == 0 ? first + count : capacity
        let isPlaced = rows <= indices.upperBound + 1 && (capacity == 0 || first < capacity && count <= capacity)
        let isHeld = (0...buffer.length).contains(offset) && (rows == 0 || size <= buffer.length - offset && rows - 1 <= (buffer.length - offset - size) / stride)
        let isMarked = present.map { bits in bits.offset >= 0 && (rows + 7) / 8 <= bits.buffer.length - bits.offset } ?? true
        try RenderingError.require(isPlaced && isHeld && isMarked, .parameters)
        self.firstRow = firstRow
        let read: @Sendable (any MTLBuffer, Int, Double) -> Double = { numbers, place, origin in unsafe numbers.contents().loadUnaligned(fromByteOffset: place, as: Number.self).offset(from: origin) }
        memory = Memory(numbers: buffer, offset: offset, present: present, read: read, source: .borrowed(revision: revision))
        record = chart_column(
            values: buffer.gpuAddress + UInt64(offset), present: present.map { bits in bits.buffer.gpuAddress + UInt64(bits.offset) } ?? 0, origin: .init(), number: 0, stride: UInt32(stride),
            first: UInt32(first), capacity: UInt32(capacity), scalar: Number.scalar, count: UInt32(count))
    }

    public init<Number: ChartNumber>(_ values: [Number], on device: any MTLDevice) throws(RenderingError) {
        self = try Self(device.buffer(copying: values.span, label: "Chart.Column"), of: Number.self, count: values.count).tracked(as: .copied(UUID()), in: Order(values))
    }

    public static func packed<Number: ChartNumber>(_ groups: [[Number]], on device: any MTLDevice) throws(RenderingError) -> [Self] {
        let offsets = groups.map(\.count).reductions(0, +)
        let count = offsets.last ?? 0
        try RenderingError.require(UInt32(exactly: count) != nil, .parameters)
        let buffer = try device.buffer(of: Number.self, count: max(1, count), options: .storageModeShared, label: "Chart.Column")
        let source = Source.copied(UUID())
        return try zip(groups, offsets).map { group, first throws(RenderingError) in
            buffer.store(group[...], at: first)
            return try Self(buffer, of: Number.self, count: group.count, first: first).tracked(as: source, in: Order(group, startingAt: first))
        }
    }

    init<Record: BitwiseCopyable>(_ records: any MTLBuffer, member: PartialKeyPath<Record>, lane: Int = 0, count: Int, first: Int = 0) throws(RenderingError) {
        let (stride, width) = (MemoryLayout<Record>.stride, MemoryLayout<Float>.stride)
        let start = MemoryLayout<Record>.place(of: member) ?? stride
        try RenderingError.require(lane >= 0 && lane < (stride - start) / width, .absent, at: String(describing: member), stating: "A column reads a stored member")
        try self.init(records, of: Float.self, count: count, offset: start + lane * width, stride: stride, first: first)
    }

    private init(_ scalar: chart_scalar, shift: Double = 0) {
        (memory, self.shift) = (nil, shift)
        record = chart_column(values: 0, present: 0, origin: .init(), number: 0, stride: 0, first: 0, capacity: 0, scalar: scalar, count: 0)
    }

    public var count: Int? { memory == nil ? nil : Int(record.count) }

    public static func number(_ value: Double) -> Self { Self(.constant, shift: value) }

    public consuming func shifted(by offset: Double) -> Self {
        shift += offset
        return self
    }

    fileprivate consuming func tracked(as source: Source, in order: Order) -> Self {
        memory?.source = source
        memory?.order = order
        return self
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

    consuming func sliced(to rows: Range<Int>) -> Self {
        let held = count.map { rows.clamped(to: firstRow..<(firstRow + $0)) } ?? rows
        let first = memory == nil || held.isEmpty ? 0 : Int(record.first) + (held.lowerBound - firstRow)
        (record.first, record.count) = (UInt32(record.capacity == 0 ? first : first % Int(record.capacity)), memory == nil ? 0 : UInt32(held.count))
        firstRow = held.lowerBound
        return self
    }

    // --- [PROJECTION]

    func measured(from origin: Double = 0) -> chart_column {
        let (base, rest) = reference(origin)
        let high = Float(base)
        var measured = record
        measured.origin = SIMD2(high, Float((base - Double(high)) + rest))
        (measured.number, measured.scalar) = count == 0 ? (.nan, .constant) : (Float(-base - rest), record.scalar)
        return measured
    }

    func projection(over count: Int, from origin: Double) -> Projection? {
        let ((base, rest), first, last) = (reference(origin), Int(record.first), Double(record.scalar == .row ? max(0, count - 1) : 0))
        let isSingle = record.scalar == .float32 || record.scalar == .float16
        let order = memory == nil ? Order(over: 0...last, rise: last == 0 ? -1 : 0) : memory?.order
        return order.flatMap { order in
            order.range.flatMap { range in
                let (low, high) = ((range.lowerBound - base) - rest, (range.upperBound - base) - rest)
                let isWhole = base.rounded() == base && rest == 0 && max(abs(low), abs(high)) <= 0x1p24
                let integral = isWhole && order.fractional < first && max(abs(range.lowerBound), abs(range.upperBound), abs(base)) < 0x1p53
                let isExact = order.tie < first && (integral || isSingle && base == 0 && rest == 0 && order.subnormal < first)
                return low <= high && low.isFinite && high.isFinite
                    ? Projection(range: low...high, isContinuous: order.invalid < first, rises: order.fall < first, falls: order.rise < first, isStrict: isExact) : nil
            }
        }
    }

    private var reference: @Sendable (Double) -> (base: Double, rest: Double) {
        { [shift, firstRow, scalar = record.scalar] origin in
            let base = origin - shift
            let removed = origin - base
            return (scalar == .row ? -Int64(firstRow).offset(from: base) : base, (origin - (base + removed)) + (removed - shift))
        }
    }
}

extension ChartColumn: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        let isPlaced = lhs.firstRow == rhs.firstRow && lhs.shift.bitPattern == rhs.shift.bitPattern
        return isPlaced && (lhs.memory?.source == rhs.memory?.source && identical(lhs.record, rhs.record) || lhs.repeats(rhs))
    }

    private func repeats(_ other: Self) -> Bool {
        func bytes(_ memory: Memory, _ record: chart_column) -> UnsafeRawBufferPointer {
            let start = memory.offset + Int(record.first) * Int(record.stride)
            return unsafe UnsafeRawBufferPointer(start: memory.numbers.contents() + start, count: Int(record.count) * Int(record.stride))
        }
        return switch (memory, other.memory, memory?.source, other.memory?.source) {
        case (let own?, let given?, .copied?, .copied?) where record.scalar == other.record.scalar && record.count == other.record.count && record.stride == other.record.stride:
            withExtendedLifetime((own.numbers, given.numbers)) { unsafe bytes(own, record).elementsEqual(bytes(given, other.record)) }
        default: false
        }
    }
}

extension ChartColumn {
    public func number(at row: Int, on renderer: Renderer) async throws(RenderingError) -> Double? { try await reader(using: renderer.offscreenRing())(row, 0) }

    func reader(using ring: @autoclosure () throws(RenderingError) -> FrameRing) async throws(RenderingError) -> @Sendable (Int, Double) -> Double? {
        switch memory {
        case nil:
            return { [reference, scalar = record.scalar] row, origin in
                let (base, rest) = reference(origin)
                let value = (scalar == .row ? Int64(row).offset(from: base) : -base) - rest
                return value.isFinite ? value : nil
            }
        case let memory?:
            let buffers = memory.buffers
            let held = buffers.contains { $0.storageMode == .private } ? try await ring().readable(buffers) : buffers
            let (first, capacity, stride, rows) = (Int(record.first), Int(record.capacity), Int(record.stride), 0..<Int(record.count))
            return { [reference, read = memory.read, offset = memory.offset, mask = memory.present?.offset] row, origin in
                rows.contains(row)
                    ? withExtendedLifetime(held) {
                        let (base, rest) = reference(origin)
                        let slot = capacity == 0 ? first + row : (first + row) % capacity
                        let isPresent = mask.map { start in unsafe held[held.count - 1].contents().load(fromByteOffset: start + slot / 8, as: UInt8.self) >> (slot % 8) & 1 == 1 } ?? true
                        let number = isPresent ? read(held[0], offset + slot * stride, base) - rest : .nan
                        return number.isFinite ? number : nil
                    } : nil
            }
        }
    }
}

public final class ChartSignal<Number: ChartNumber>: Sendable {
    private struct State {
        var storage: any MTLBuffer
        var firstRow = 0
        var written = 0
        var order = ChartColumn.Order()
        var lows: ArraySlice<Int> = []
        var highs: ArraySlice<Int> = []

        mutating func observe(from start: Int, to end: Int, keeping first: Int) {
            let (storage, stride) = (storage, MemoryLayout<Number>.stride)
            func value(_ slot: Int) -> Number { unsafe storage.contents().loadUnaligned(fromByteOffset: slot * stride, as: Number.self) }
            func retain(_ indices: inout ArraySlice<Int>, _ index: Int, before: (Number, Number) -> Bool, _ number: Number) {
                let end = indices.partitioningIndex { !before(value($0), number) }
                indices.removeLast(indices.endIndex - end)
                indices.append(index)
            }
            lows.removeFirst(lows.partitioningIndex { $0 >= first } - lows.startIndex)
            highs.removeFirst(highs.partitioningIndex { $0 >= first } - highs.startIndex)
            (start..<end).forEach { slot in
                order.observe(value(slot), at: slot) { number in
                    retain(&lows, slot, before: <, number)
                    retain(&highs, slot, before: >, number)
                }
            }
            order.range = lows.first.flatMap { low in highs.first.map { high in value(low).number...value(high).number } }
        }
    }

    private let id = UUID()
    private let kept: Int
    private let state: Mutex<State>

    public init(keeping count: Int, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require(count: count, within: 1...Int(UInt32.max) / 2, at: "keeping", of: "rows a signal keeps")
        kept = count
        state = Mutex(State(storage: try Self.storage(for: count, on: device)))
    }

    public var column: ChartColumn { get throws(RenderingError) { try append([]) } }

    @discardableResult public func append(_ values: [Number]) throws(RenderingError) -> ChartColumn {
        try state.withLock { state throws(RenderingError) in
            let (written, overflow) = state.written.addingReportingOverflow(values.count)
            try RenderingError.require(!overflow, .parameters)
            let rows = max(written - kept, 0)..<written
            let rollover = written - state.firstRow > 2 * kept ? try Self.storage(for: kept, on: state.storage.device) : nil
            let storage = rollover ?? state.storage
            let (first, stride, count) = (rollover == nil ? state.firstRow : rows.lowerBound, MemoryLayout<Number>.stride, min(kept, values.count))
            let (start, end) = (written - first - count, written - first)
            let column = try ChartColumn(storage, of: Number.self, count: rows.count, first: rows.lowerBound - first, firstRow: rows.lowerBound)
            switch rollover {
            case let replacement?:
                unsafe replacement.contents().copyMemory(from: state.storage.contents() + (start > 0 ? first - state.firstRow : 0) * stride, byteCount: start * stride)
                state = State(storage: replacement, firstRow: first)
            case nil: ()
            }
            storage.store(values.suffix(count), at: start)
            state.observe(from: rollover == nil ? start : 0, to: end, keeping: rows.lowerBound - first)
            state.written = written
            return column.tracked(as: .signal(id), in: state.order)
        }
    }

    private static func storage(for count: Int, on device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
        try device.buffer(of: Number.self, count: 2 * count, options: .storageModeShared, label: "Chart.Signal")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLBuffer {
    fileprivate func store<Number: ChartNumber>(_ values: ArraySlice<Number>, at row: Int) {
        values.withUnsafeBytes { bytes in unsafe UnsafeMutableRawBufferPointer(start: contents() + row * MemoryLayout<Number>.stride, count: bytes.count).copyMemory(from: bytes) }
    }
}

extension FrameRing {
    fileprivate func readable(_ buffers: [any MTLBuffer]) async throws(RenderingError) -> [any MTLBuffer] {
        try RenderingError.require(buffers.allSatisfy { $0.device === device }, .sameDevice)
        let copies = try buffers.map { source throws(RenderingError) -> any MTLBuffer in
            source.storageMode == .private ? try device.buffer(of: UInt8.self, count: source.length, options: .storageModeShared, label: "Chart.Numbers") : source
        }
        let passes = zip(buffers, copies).filter { source, copy in source !== copy }.map { source, copy in Pass.copy(from: source, to: copy, size: source.length) }
        let ticket = try await submit(label: "Chart.Numbers") { graph throws(RenderingError) in try graph.encode(passes, label: "Chart.Numbers") }
        _ = try await ticket.completion()
        return copies
    }
}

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
