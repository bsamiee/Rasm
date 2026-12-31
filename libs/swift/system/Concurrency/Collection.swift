private import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection where Element: Sendable {
    public func concurrentMap<Output: Sendable, E: Error>(maxConcurrent: Int? = nil, _ transform: @escaping @Sendable (Element) async throws(E) -> Output) async throws(E) -> [Output] {
        var outputs = [Output?](repeating: nil, count: count)
        try await traverse(maxConcurrent: maxConcurrent, transform) { offset, output in outputs[offset] = .some(output) }
        return outputs.compactMap(\.self)
    }

    public func concurrentForEach<E: Error>(maxConcurrent: Int? = nil, _ operation: @escaping @Sendable (Element) async throws(E) -> Void) async throws(E) {
        try await traverse(maxConcurrent: maxConcurrent, operation) { _, _ in }
    }

    fileprivate func traverse<Output: Sendable, E: Error>(maxConcurrent: Int?, _ transform: @escaping @Sendable (Element) async throws(E) -> Output, receive: (Int, Output) -> Void) async throws(E) {
        let width = maxConcurrent ?? ProcessInfo.processInfo.activeProcessorCount
        precondition(width > 0, "Concurrent work requires a positive limit")
        let completed: Result<Void, E> =
            isEmpty
            ? .success(())
            : await withTaskGroup(of: (Int, Result<Output, E>).self) { group in
                defer { group.cancelAll() }
                var pending = enumerated().makeIterator()
                func start(in group: inout TaskGroup<(Int, Result<Output, E>)>) {
                    pending.next().map { offset, element in group.addTask { (offset, await Result { () async throws(E) in try await transform(element) }) } }
                }
                (0..<Swift.min(width, count)).forEach { _ in start(in: &group) }
                while let (offset, result) = await group.next() {
                    switch result {
                    case .success(let output):
                        receive(offset, output)
                        start(in: &group)
                    case .failure(let failure): return Result<Void, E>.failure(failure)
                    }
                }
                return .success(())
            }
        try completed.get()
    }
}

extension Array where Element: Sendable {
    package func concurrentMap<Output: Sendable>(reusing cached: (Element) -> Output?, _ transform: @escaping @Sendable (Element) async -> Output) async -> [Output] {
        var outputs = map(cached)
        let missing = indices.filter { outputs[$0] == nil }
        await missing.traverse(maxConcurrent: nil, { index in await transform(self[index]) }, receive: { offset, output in outputs[missing[offset]] = .some(output) })
        return outputs.compactMap(\.self)
    }
}
