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
            where: { element in
                let existing = cached(element)
                outputs.append(existing)
                return existing == nil
            }, receive: { offset, output in outputs[offset] = .some(output) })
        return outputs.compactMap(\.self)
    }

    public func concurrentForEach<E: Error>(maxConcurrent: Int? = nil, _ operation: @escaping @Sendable (Element) async throws(E) -> Void) async throws(E) {
        try await traverse(maxConcurrent: maxConcurrent, operation) { _, _ in }
    }

    private func traverse<Output: Sendable, E: Error>(
        maxConcurrent: Int?, _ transform: @escaping @Sendable (Element) async throws(E) -> Output, where needsWork: (Element) -> Bool = { _ in true }, receive: (Int, Output) -> Void
    ) async throws(E) {
        let width = maxConcurrent ?? ProcessInfo.processInfo.activeProcessorCount
        precondition(width > 0, "Concurrent work requires a positive limit")
        let completed: Result<Void, E> = await withTaskGroup(of: (Int, Result<Output, E>).self) { group in
            let pending = AnyIterator(enumerated().makeIterator())
            func start(_ count: Int, in group: inout TaskGroup<(Int, Result<Output, E>)>) {
                withoutActuallyEscaping(needsWork) { needsWork in
                    pending.lazy.filter { needsWork($0.element) }.prefix(count).forEach { offset, element in
                        group.addTask { (offset, await Result { () async throws(E) in try await transform(element) }) }
                    }
                }
            }
            start(width, in: &group)
            while let (offset, result) = await group.next() {
                switch result {
                case .success(let output):
                    receive(offset, output)
                    start(1, in: &group)
                case .failure(let failure):
                    group.cancelAll()
                    return .failure(failure)
                }
            }
            return .success(())
        }
        try completed.get()
    }
}
