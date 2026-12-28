private import Foundation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Collection where Element: Sendable {
    public func concurrentMap<Output: Sendable, E: Error>(maxConcurrent: Int? = nil, _ transform: @escaping @Sendable (Element) async throws(E) -> Output) async throws(E) -> [Output] {
        let width = maxConcurrent ?? ProcessInfo.processInfo.activeProcessorCount
        precondition(width > 0, "Concurrent work requires a positive limit")
        return try await withTaskGroup(of: (offset: Int, outcome: Result<Output, E>).self) { group in
            defer { group.cancelAll() }
            var pending = enumerated().makeIterator()
            var outputs = [Output?](repeating: nil, count: count)
            func startNext(in group: inout TaskGroup<(offset: Int, outcome: Result<Output, E>)>) {
                switch pending.next() {
                case (let offset, let element)?: group.addTask { (offset, await Result { () async throws(E) in try await transform(element) }) }
                case nil: ()
                }
            }

            outputs.indices.prefix(width).forEach { _ in startNext(in: &group) }
            while let finished = await group.next() {
                switch finished.outcome {
                case .success(let output):
                    outputs[finished.offset] = output
                    startNext(in: &group)
                case .failure(let failure): return Result<[Output], E>.failure(failure)
                }
            }
            return .success(outputs.compactMap(\.self))
        }.get()
    }
}
