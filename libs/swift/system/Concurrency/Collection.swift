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

    private func traverse<Output: Sendable, E: Error>(
        maxConcurrent: Int?, _ transform: @escaping @Sendable (Element) async throws(E) -> Output, receive: (Int, Output) -> Void
    ) async throws(E) {
        let width = maxConcurrent ?? ProcessInfo.processInfo.activeProcessorCount
        precondition(width > 0, "Concurrent work requires a positive limit")
        try await withTaskGroup(of: (offset: Int, outcome: Result<Output, E>).self) { group in
            defer { group.cancelAll() }
            let pending = AnyIterator(enumerated().makeIterator())
            func start(_ count: Int, in group: inout TaskGroup<(offset: Int, outcome: Result<Output, E>)>) {
                pending.prefix(count).forEach { offset, element in group.addTask { (offset, await Result { () async throws(E) in try await transform(element) }) } }
            }

            start(width, in: &group)
            while let finished = await group.next() {
                switch finished.outcome {
                case .success(let output):
                    receive(finished.offset, output)
                    start(1, in: &group)
                case .failure(let failure): return Result<Void, E>.failure(failure)
                }
            }
            return .success(())
        }.get()
    }
}
