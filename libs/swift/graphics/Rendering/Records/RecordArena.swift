package import Foundation
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class RecordArena {
    package static let alignment = Int(field_alignment)

    private var releases: [() -> Void] = []

    package init() {}

    deinit { releases.reversed().forEach { release in release() } }

    // --- [LIFECYCLE]

    package static func with<Result, Failure: Error>(_ body: (RecordArena) throws(Failure) -> Result) throws(Failure) -> Result {
        let arena = RecordArena()
        defer { extendLifetime(arena) }
        return try body(arena)
    }

    package func keep(_ object: AnyObject) { releases.append { extendLifetime(object) } }

    // --- [BYTES]

    package static func aligned(_ count: Int, alignment: Int = RecordArena.alignment) -> Int {
        let remainder = count % alignment
        return remainder == 0 ? count : count + (alignment - remainder)
    }

    @unsafe package func room(_ count: Int, alignment: Int = RecordArena.alignment) -> UnsafeMutableRawPointer {
        let block = UnsafeMutableRawPointer.allocate(byteCount: max(count, 1), alignment: max(alignment, Self.alignment))
        releases.append { unsafe block.deallocate() }
        return unsafe block
    }

    @unsafe package func copy(_ bytes: Data, alignment: Int = RecordArena.alignment) -> UnsafeMutableRawPointer {
        let first = unsafe room(bytes.count, alignment: alignment)
        unsafe bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: first, count: bytes.count))
        return unsafe first
    }

    // --- [ELEMENTS]

    @unsafe package func rows<Row: BitwiseCopyable>(_ count: Int, of _: Row.Type = Row.self) -> UnsafeMutablePointer<Row> {
        unsafe room(count * MemoryLayout<Row>.stride, alignment: MemoryLayout<Row>.alignment).bindMemory(to: Row.self, capacity: count)
    }

    @unsafe private func allocate<Element>(_ elements: some Collection<Element>) -> UnsafeMutablePointer<Element> {
        let count = elements.count
        let first = UnsafeMutablePointer<Element>.allocate(capacity: count)
        _ = unsafe UnsafeMutableBufferPointer(start: first, count: count).initialize(fromContentsOf: elements)
        releases.append {
            unsafe first.deinitialize(count: count)
            unsafe first.deallocate()
        }
        return unsafe first
    }

    @unsafe package func copy<Element>(_ elements: some Collection<Element>) -> UnsafePointer<Element> { unsafe UnsafePointer(allocate(elements)) }
    @unsafe package func buffer<Element>(_ elements: some Collection<Element>) -> UnsafePointer<Element>? { unsafe elements.isEmpty ? nil : copy(elements) }
    @unsafe package func value<Value>(_ value: Value) -> UnsafePointer<Value> { unsafe copy(CollectionOfOne(value)) }
    @unsafe package func stored<Value>(_ value: Value?) -> UnsafePointer<Value>? { unsafe value.map { held in unsafe self.value(held) } }
    @unsafe package func text(_ text: String) -> UnsafePointer<CChar> { unsafe copy(text.utf8CString) }

    @unsafe package func list<Element: BitwiseCopyable>(_ elements: [Element]) -> UnsafeMutablePointer<Element>? { unsafe elements.isEmpty ? nil : allocate(elements) }

    @unsafe package func list<Element: BitwiseCopyable>(_ value: Element?) -> UnsafeMutablePointer<Element>? { unsafe value.map { item in unsafe allocate(CollectionOfOne(item)) } }
}
