private import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence where Element: Sendable {
    public func concurrentMap<Output: Sendable, E: Error>(
        maxConcurrent: Int? = nil, reusing cached: (Element) -> Output? = { _ in nil }, _ transform: @escaping @Sendable (Element) async throws(E) -> Output
    ) async throws(E) -> [Output] {
        var outputs: [Output?] = []
        outputs.reserveCapacity(underestimatedCount)
        try await traverse(
            maxConcurrent: maxConcurrent, transform,
            reusing: { element in
                let existing = cached(element)
                outputs.append(existing)
                return existing
            }, receive: { offset, output in outputs[offset] = .some(output) })
        return outputs.compactMap(\.self)
    }

    public func concurrentForEach<E: Error>(maxConcurrent: Int? = nil, _ operation: @escaping @Sendable (Element) async throws(E) -> Void) async throws(E) {
        try await traverse(maxConcurrent: maxConcurrent, operation) { _, _ in }
    }

    private func traverse<Output: Sendable, E: Error>(
        maxConcurrent: Int?, _ transform: @escaping @Sendable (Element) async throws(E) -> Output, reusing cached: (Element) -> Output? = { _ in nil }, receive: ((Int, Output)) -> Void
    ) async throws(E) {
        let width = maxConcurrent ?? ProcessInfo.processInfo.activeProcessorCount
        precondition(width > 0, "Concurrent work requires a positive limit")
        try await withTaskGroup(of: Result<(Int, Output), E>.self) { group -> Result<Void, E> in
            var active = 0
            func drain(to count: Int) async throws(E) {
                while active > count, let result = await group.next() {
                    try receive(result.get())
                    active -= 1
                }
            }

            do throws(E) {
                for (offset, element) in enumerated() where cached(element) == nil {
                    group.addTask { await Result { () async throws(E) in (offset, try await transform(element)) } }
                    active += 1
                    try await drain(to: width - 1)
                }
                try await drain(to: 0)
                return .success(())
            } catch {
                group.cancelAll()
                return .failure(error)
            }
        }.get()
    }
}
