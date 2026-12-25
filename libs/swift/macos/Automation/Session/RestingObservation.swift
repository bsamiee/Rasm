internal import Concurrency

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AsyncSequence where Failure == Never {
    func forEach(resting multiple: Double, clock: some Clock<Duration>, until demands: () async -> AsyncStream<Void>, perform operation: (Element) async -> Void) async {
        await forEach { element in
            let started = clock.now
            await operation(element)
            let rest = started.duration(to: clock.now) * multiple
            let demand = await demands()
            _ = await Task.withDeadline(in: rest, clock: clock) { await demand.first { _ in true } }
        }
    }
}
