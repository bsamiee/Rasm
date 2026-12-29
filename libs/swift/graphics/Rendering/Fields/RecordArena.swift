package import Foundation
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@safe package final class RecordArena {
    package static let alignment = Int(field_alignment)

    private var held = unsafe [UnsafeMutableRawBufferPointer]()
    private var releases: [() -> Void] = []
    private var objects: [AnyObject] = []

    package init() {}

    package func keep(_ object: AnyObject) { objects.append(object) }

    package static func aligned(_ count: Int, alignment: Int = RecordArena.alignment) -> Int { (count + alignment - 1) / alignment * alignment }

    @unsafe package func room(_ count: Int) -> UnsafeMutableRawPointer {
        let block = UnsafeMutableRawBufferPointer.allocate(byteCount: max(count, 1), alignment: Self.alignment)
        unsafe held.append(block)
        return unsafe block.baseAddress.unsafelyUnwrapped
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

    @unsafe package func list<Element: BitwiseCopyable>(_ elements: [Element]) -> UnsafeMutablePointer<Element>? {
        let first = unsafe elements.isEmpty ? nil : room(elements.count * MemoryLayout<Element>.stride)
        return unsafe first.map { first in
            elements.withUnsafeBytes { bytes in unsafe first.copyMemory(from: bytes.baseAddress.unsafelyUnwrapped, byteCount: bytes.count) }
            return unsafe first.bindMemory(to: Element.self, capacity: elements.count)
        }
    }

    @unsafe package func list<Element: BitwiseCopyable>(_ value: Element?) -> UnsafeMutablePointer<Element>? {
        unsafe value.map { value in
            let first = unsafe room(MemoryLayout<Element>.stride).bindMemory(to: Element.self, capacity: 1)
            unsafe first.initialize(to: value)
            return unsafe first
        }
    }

    deinit {
        releases.reversed().forEach { release in release() }
        unsafe held.forEach { block in unsafe block.deallocate() }
    }
}
