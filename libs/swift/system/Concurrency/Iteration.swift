private import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncSequence where Failure == Never {
    public func forEach<E: Error>(isolation _: isolated (any Actor)? = #isolation, _ operation: (Element) async throws(E) -> Void) async throws(E) {
        for await element in self { try await operation(element) }
    }
}

extension AsyncSequence {
    public func forEach(isolation _: isolated (any Actor)? = #isolation, _ operation: (Element) async throws(Failure) -> Void) async throws(Failure) {
        for try await element in self { try await operation(element) }
    }
}

extension Collection where Element: Sendable {
    public func concurrentMap<Output: Sendable, E: Error>(maxConcurrent: Int? = nil, _ transform: @escaping @Sendable (Element) async throws(E) -> Output) async throws(E) -> [Output] {
        let parallelism = maxConcurrent ?? ProcessInfo.processInfo.activeProcessorCount
        precondition(parallelism > 0, "Concurrent work requires a positive limit")
        return try await withTaskGroup(of: (offset: Int, outcome: Result<Output, E>).self) { group in
            let size = count
            var pending = enumerated().makeIterator()
            var ordered = [Output?](repeating: nil, count: size)
            func submit(_ group: inout TaskGroup<(offset: Int, outcome: Result<Output, E>)>) {
                switch pending.next() {
                case .some((let offset, let element)): group.addTask { (offset, await Result { () async throws(E) in try await transform(element) }) }
                case nil: ()
                }
            }

            (0..<Swift.min(size, parallelism)).forEach { _ in submit(&group) }
            while let finished = await group.next() {
                switch finished.outcome {
                case .success(let value):
                    ordered[finished.offset] = .some(value)
                    submit(&group)
                case .failure(let error):
                    group.cancelAll()
                    return Result<[Output], E>.failure(error)
                }
            }
            return .success(ordered.compactMap(\.self))
        }.get()
    }
}
