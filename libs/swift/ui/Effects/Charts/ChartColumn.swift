internal import Algorithms
public import ChartsLayout
internal import Concurrency
internal import Encoding
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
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

extension ChartNumber {
    fileprivate var parts: (Double, Double) {
        let whole = number
        return (whole, whole.ulp > 1 ? offset(from: whole) : 0)
    }
}

public struct ChartColumn: Sendable {
    fileprivate enum Source: Hashable, Sendable {
        case borrowed(revision: UInt64)
        case copied(UUID)
        case signal(UUID)
    }

    fileprivate struct Order: Sendable {
        var bounds: (low: (Double, Double), high: (Double, Double))?
        var rise = -1
        private(set) var fall = -1
        private(set) var tie = -1
        private(set) var invalid = -1
        private(set) var subnormal = -1
        private(set) var fractional = -1
        private var last: (row: Int, parts: (Double, Double))?

        init(through end: Double? = nil) {
            bounds = end.map { ((0, 0), ($0, 0)) }
            rise = (end ?? 0) == 0 ? -1 : 0
        }

        init<Number: ChartNumber>(_ values: [Number], startingAt first: Int = 0) { values.enumerated().forEach { index, value in observe(value, at: first + index) } }

        mutating func observe<Number: ChartNumber>(_ value: Number, at row: Int, retaining retain: (Number) -> Void = { _ in }) {
            let parts = value.parts
            switch last ?? (row: -1, parts: parts) {
            case _ where !parts.0.isFinite: invalid = row
            case let former:
                let number = parts.0
                let normal = Number.scalar == .float16 ? Double(Float16.leastNormalMagnitude) : Double(Float.leastNormalMagnitude)
                rise = former.parts < parts ? former.row : rise
                fall = former.parts > parts ? former.row : fall
                tie = former.parts == parts ? former.row : tie
                fractional = number.rounded() == number ? fractional : row
                subnormal = number != 0 && abs(number) < normal ? row : subnormal
                let (low, high) = bounds ?? (parts, parts)
                bounds = (parts < low ? parts : low, parts > high ? parts : high)
                last = (row, parts)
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

        func staged(_ record: chart_column, split: Int, using ring: FrameRing) async throws(RenderingError) -> (Self, Self?) {
            try RenderingError.require(numbers.device === ring.device, .sameDevice)
            let (first, wrapped, stride) = (Int(record.first), Int(record.count) - split, Int(record.stride))
            func end(_ rows: Int) -> Int { rows == 0 ? 0 : (rows - 1) * stride + record.scalar.size }
            func spans(_ base: Int, _ head: Range<Int>, prefix: Int) -> IndexSet {
                IndexSet(integersIn: (base + head.lowerBound)..<(base + head.upperBound)).union(IndexSet(integersIn: base..<(base + prefix)))
            }
            let values = spans(offset, (first * stride)..<end(first + split), prefix: end(wrapped))
            let mask = present.map { spans($0.offset, (first / 8)..<((first + split + 7) / 8), prefix: (wrapped + 7) / 8) } ?? IndexSet()
            var copies: [Pass] = []
            func stage(_ source: any MTLBuffer, _ bytes: IndexSet) throws(RenderingError) -> (buffer: any MTLBuffer, offset: (Int, Int) -> Int) {
                switch source.storageMode {
                case .private:
                    let copy = try ring.device.buffer(of: UInt8.self, count: bytes.count, options: .storageModeShared, label: "Chart.Numbers")
                    func packed(_ byte: Int) -> Int { bytes.count(in: 0..<byte) }
                    copies += bytes.rangeView.map { span in Pass.copy(from: source, to: copy, size: span.count, sourceOffset: span.lowerBound, targetOffset: packed(span.lowerBound)) }
                    return (copy, { base, start in packed(base + start) - start })
                default: return (source, { base, _ in base })
                }
            }
            let shared = present?.buffer === numbers
            let data = try stage(numbers, shared ? values.union(mask) : values)
            let bits = try present.map { view throws(RenderingError) in try shared ? data : stage(view.buffer, mask) }
            let ticket = try await ring.submit(label: "Chart.Numbers") { [copies] graph throws(RenderingError) in try graph.encode(copies, label: "Chart.Numbers") }
            _ = try await ticket.completion()
            try RenderingError.checkCancellation()
            func placed(at slot: Int) -> Self {
                let presence = present.flatMap { view in bits.map { ($0.buffer, $0.offset(view.offset, slot / 8)) } }
                return Self(numbers: data.buffer, offset: data.offset(offset, slot * stride), present: presence, read: read, source: source)
            }
            return (placed(at: first), wrapped == 0 ? nil : placed(at: 0))
        }

        func value(at slot: Int, stride: Int, from origin: Double) -> Double? {
            withExtendedLifetime(self) {
                let isPresent = present.map { bits in unsafe bits.buffer.contents().load(fromByteOffset: bits.offset + slot / 8, as: UInt8.self) >> (slot % 8) & 1 == 1 } ?? true
                return isPresent ? read(numbers, offset + slot * stride, origin) : nil
            }
        }
    }

    public static let rows = Self(.row)

    public private(set) var firstRow = 0
    private var record: chart_column
    private var memory: Memory?
    private var shift = 0.0

    static func slotCount(first: Int, count: Int, capacity: Int) -> Int? {
        switch (count, capacity) {
        case (0, _): 0
        case (_, 0): first + count <= Int(UInt32.max) + 1 ? first + count : nil
        default: first < capacity && count <= capacity ? capacity : nil
        }
    }

    public init<Number: ChartNumber>(
        _ buffer: any MTLBuffer, of _: Number.Type, count: Int, offset: Int = 0, stride: Int = MemoryLayout<Number>.stride, first: Int = 0, capacity: Int = 0,
        present: (buffer: any MTLBuffer, offset: Int)? = nil, firstRow: Int = 0, revision: UInt64 = 0
    ) throws(RenderingError) {
        let (indices, size) = (0...Int(UInt32.max), MemoryLayout<Number>.size)
        try RenderingError.require(
            [count, first, capacity, stride].allSatisfy(indices.contains) && stride > 0 && firstRow >= 0 && count <= Int.max - firstRow && size > 0 && Number.scalar.size == size, .parameters)
        try RenderingError.require(present.map { bits in bits.buffer.device === buffer.device } ?? true, .sameDevice)
        let rows = try RenderingError.require(Self.slotCount(first: first, count: count, capacity: capacity), or: .unmet(.parameters))
        let isHeld = (0...buffer.length).contains(offset) && (rows == 0 || size <= buffer.length - offset && rows - 1 <= (buffer.length - offset - size) / stride)
        let isMarked = present.map { bits in bits.offset >= 0 && (rows + 7) / 8 <= bits.buffer.length - bits.offset } ?? true
        try RenderingError.require(isHeld && isMarked, .parameters)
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
            try buffer.store(group.span, at: first)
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

    func projection(over count: Int, from origin: Double, on scale: shading_value_scale? = nil) -> Projection? {
        let ((base, rest), first, last) = (reference(origin), Int(record.first), Double(record.scalar == .row ? max(0, count - 1) : 0))
        let isSingle = record.scalar == .float32 || record.scalar == .float16
        let order = memory == nil ? Order(through: last) : memory?.order
        return order.flatMap { order in
            order.bounds.flatMap { lower, upper in
                let (low, high) = ((lower.0 - base) + (lower.1 - rest), (upper.0 - base) + (upper.1 - rest))
                let fits = scale.map { scale in scale.period == 0 && chart_frame.share(on: scale, of: Float(low)).isFinite && chart_frame.share(on: scale, of: Float(high)).isFinite } ?? true
                let isWhole = base.rounded() == base && rest == 0 && max(abs(low), abs(high)) <= 0x1p24
                let integral = isWhole && order.fractional < first && max(abs(lower.0), abs(upper.0), abs(base)).ulp <= 1
                let isExact = order.tie < first && (integral || isSingle && base == 0 && rest == 0 && order.subnormal < first)
                return fits && low <= high && low.isFinite && high.isFinite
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
    public func number(at row: Int, on renderer: Renderer) async throws(RenderingError) -> Double? { try await offset(at: row, from: 0, on: renderer) }

    public func offset(at row: Int, from origin: Double, on renderer: Renderer) async throws(RenderingError) -> Double? { try await offset(at: row, from: origin, using: renderer.offscreenRing()) }

    func offset(at row: Int, from origin: Double, using ring: @autoclosure () throws(RenderingError) -> FrameRing) async throws(RenderingError) -> Double? {
        try RenderingError.checkCancellation()
        switch count {
        case nil: return try await reader(using: ring())(row, origin)
        case let count? where (0..<count).contains(row):
            let start = firstRow + row
            return try await sliced(to: start..<(start + 1)).reader(using: ring())(0, origin)
        case .some: return nil
        }
    }

    func reader(using ring: @autoclosure () throws(RenderingError) -> FrameRing) async throws(RenderingError) -> @Sendable (Int, Double) -> Double? {
        try RenderingError.checkCancellation()
        switch memory {
        case nil:
            return { [reference, scalar = record.scalar] row, origin in
                let (base, rest) = reference(origin)
                let value = (scalar == .row ? Int64(row).offset(from: base) : -base) - rest
                return value.isFinite ? value : nil
            }
        case .some where record.count == 0: return { _, _ in nil }
        case let memory?:
            let (first, capacity, stride, count) = (Int(record.first), Int(record.capacity), Int(record.stride), Int(record.count))
            let split = capacity == 0 ? count : min(count, capacity - first)
            let staging = memory.numbers.storageMode == .private || memory.present?.buffer.storageMode == .private
            let (head, tail) = staging ? try await memory.staged(record, split: split, using: ring()) : (memory, nil)
            return { [reference] row, origin in
                let (base, rest) = reference(origin)
                let raw: Double? =
                    switch row {
                    case 0..<split: head.value(at: first + row, stride: stride, from: base)
                    case split..<count: (tail ?? head).value(at: row - split, stride: stride, from: base)
                    default: nil
                    }
                let value = (raw ?? .nan) - rest
                return value.isFinite ? value : nil
            }
        }
    }
}

public final class ChartSignal<Number: ChartNumber>: Sendable {
    private struct State {
        let storage: any MTLBuffer
        var end = 0
        var written = 0
        var order = ChartColumn.Order()
        var lows: ArraySlice<Int> = []
        var highs: ArraySlice<Int> = []

        func column(keeping kept: Int, id: UUID) throws(RenderingError) -> ChartColumn {
            let count = min(written, kept)
            return try ChartColumn(storage, of: Number.self, count: count, first: end - count, firstRow: written - count).tracked(as: .signal(id), in: order)
        }

        mutating func observe(_ values: Span<Number>, from start: Int, keeping first: Int) {
            func retain(_ indices: inout ArraySlice<Int>, _ index: Int, before: (Number, Number) -> Bool, _ number: Number) {
                let end = indices.partitioningIndex { !before(values[$0], number) }
                indices.removeLast(indices.endIndex - end)
                indices.append(index)
            }
            lows.removeFirst(lows.partitioningIndex { $0 >= first } - lows.startIndex)
            highs.removeFirst(highs.partitioningIndex { $0 >= first } - highs.startIndex)
            (start..<values.count).forEach { slot in
                order.observe(values[slot], at: slot) { number in
                    retain(&lows, slot, before: <, number)
                    retain(&highs, slot, before: >, number)
                }
            }
            order.bounds = lows.first.flatMap { low in highs.first.map { high in (values[low].parts, values[high].parts) } }
            end = values.count
        }
    }

    private let id = UUID()
    private let kept: Int
    private let state: Mutex<State>

    public init(keeping count: Int, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.require(Number.scalar.size == MemoryLayout<Number>.size && Number.scalar.size > 0, .parameters)
        try RenderingError.require(count: count, within: 1...Int(UInt32.max) / 2, at: "keeping", of: "rows a signal keeps")
        kept = count
        state = Mutex(State(storage: try Self.storage(for: count, on: device)))
    }

    public var column: ChartColumn { get throws(RenderingError) { try state.withLock { state throws(RenderingError) in try state.column(keeping: kept, id: id) } } }

    @discardableResult public func append(_ values: [Number]) throws(RenderingError) -> ChartColumn { try append(values.span) }

    @discardableResult public func append(_ values: Span<Number>) throws(RenderingError) -> ChartColumn {
        let count = values.count
        let incoming = values.extracting(last: kept)
        return try incoming.isEmpty
            ? column
            : state.withLock { state throws(RenderingError) in
                let (written, overflow) = state.written.addingReportingOverflow(count)
                try RenderingError.require(!overflow, .parameters)
                let start = state.end + incoming.count <= 2 * kept ? state.end : kept - incoming.count
                switch start {
                case state.end: break
                case let retained:
                    let storage = try Self.storage(for: kept, on: state.storage.device)
                    try unsafe state.storage.withRows(of: Number.self, count: state.end) { rows throws(RenderingError) in try storage.store(rows.extracting(last: retained), at: 0) }
                    state = State(storage: storage)
                }
                let (storage, end) = (state.storage, start + incoming.count)
                try storage.store(incoming, at: start)
                try unsafe storage.withRows(of: Number.self, count: end) { rows in state.observe(rows, from: state.end, keeping: max(0, end - kept)) }
                state.written = written
                return try state.column(keeping: kept, id: id)
            }
    }

    private static func storage(for count: Int, on device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
        try device.buffer(of: Number.self, count: 2 * count, options: .storageModeShared, label: "Chart.Signal")
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLBuffer {
    fileprivate func store<Number: ChartNumber>(_ values: Span<Number>, at row: Int) throws(RenderingError) {
        let bytes = unsafe values.bytes
        try unsafe withMutableBytes(offset: row * MemoryLayout<Number>.stride, length: bytes.byteCount) { $0.updateAll(copying: bytes) }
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
