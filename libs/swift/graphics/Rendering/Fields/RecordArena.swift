package import Foundation
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class RecordArena {
    package static let alignment = Int(field_alignment)

    private var held = unsafe [UnsafeMutableRawBufferPointer]()
    private var releases: [() -> Void] = []
    private var objects: [AnyObject] = []

    package init() {}

    package static func with<Result, Failure: Error>(_ body: (RecordArena) throws(Failure) -> Result) throws(Failure) -> Result {
        let arena = RecordArena()
        defer { withExtendedLifetime(arena) {} }
        return try body(arena)
    }

    package func keep(_ object: AnyObject) { objects.append(object) }

    package static func aligned(_ count: Int, alignment: Int = RecordArena.alignment) -> Int { (count + alignment - 1) / alignment * alignment }

    @unsafe package func room(_ count: Int, alignment: Int = RecordArena.alignment) -> UnsafeMutableRawPointer {
        let block = UnsafeMutableRawBufferPointer.allocate(byteCount: max(count, 1), alignment: max(alignment, Self.alignment))
        unsafe held.append(block)
        return unsafe block.baseAddress.unsafelyUnwrapped
    }

    @unsafe package func rows<Row: BitwiseCopyable>(_ count: Int, of _: Row.Type = Row.self) -> UnsafeMutablePointer<Row> {
        unsafe room(count * MemoryLayout<Row>.stride, alignment: MemoryLayout<Row>.alignment).bindMemory(to: Row.self, capacity: count)
    }

    @unsafe package func copy(_ bytes: Data) -> UnsafeMutableRawPointer {
        let first = unsafe room(bytes.count)
        unsafe bytes.copyBytes(to: UnsafeMutableRawBufferPointer(start: first, count: bytes.count))
        return unsafe first
    }

    @unsafe package func copy<Element>(_ elements: some Collection<Element>) -> UnsafePointer<Element> {
        let count = elements.count
        let first = UnsafeMutablePointer<Element>.allocate(capacity: count)
        _ = unsafe UnsafeMutableBufferPointer(start: first, count: count).initialize(fromContentsOf: elements)
        releases.append {
            unsafe first.deinitialize(count: count)
            unsafe first.deallocate()
        }
        return unsafe UnsafePointer(first)
    }

    @unsafe package func buffer<Element>(_ elements: some Collection<Element>) -> UnsafePointer<Element>? { unsafe elements.isEmpty ? nil : copy(elements) }

    @unsafe package func value<Value>(_ value: Value) -> UnsafePointer<Value> { unsafe copy(CollectionOfOne(value)) }

    @unsafe package func stored<Value>(_ value: Value?) -> UnsafePointer<Value>? { unsafe value.map { held in unsafe self.value(held) } }

    @unsafe package func text(_ text: String) -> UnsafePointer<CChar> { unsafe copy(text.utf8CString) }

    @unsafe package func list<Element: BitwiseCopyable>(_ elements: [Element]) -> UnsafeMutablePointer<Element>? {
        switch elements.isEmpty {
        case true: return nil
        case false:
            let first = unsafe rows(elements.count, of: Element.self)
            unsafe first.initialize(from: elements, count: elements.count)
            return unsafe first
        }
    }

    @unsafe package func list<Element: BitwiseCopyable>(_ value: Element?) -> UnsafeMutablePointer<Element>? {
        unsafe value.map { value in
            let first = unsafe rows(1, of: Element.self)
            unsafe first.initialize(to: value)
            return unsafe first
        }
    }

    deinit {
        releases.reversed().forEach { release in release() }
        unsafe held.forEach { block in unsafe block.deallocate() }
    }
}
