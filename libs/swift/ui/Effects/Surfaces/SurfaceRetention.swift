internal import Host

// --- [TYPES] ---------------------------------------------------------------------------

enum SurfaceRetention: Equatable, Sendable {
    case empty
    case held
    case leaving(Duration)
    case rested

    func next(isShown: Bool, permitsShaders: Bool, hiddenRetention: Duration?) -> Self {
        switch (self, permitsShaders, isShown, hiddenRetention) {
        case (_, false, _, _): .empty
        case (_, true, true, _), (.leaving, true, false, nil): .held
        case (.held, true, false, let rest?), (.leaving, true, false, let rest?): .leaving(rest)
        case (.empty, true, false, _), (.held, true, false, nil), (.rested, true, false, _): self
        }
    }

    @MainActor static func wait(
        for duration: Duration, clock: some Clock<Duration>, pressure: some AsyncSequence<MemoryPressure, Never> & Sendable, settle: @MainActor (SurfaceRetention) -> Void
    ) async {
        let deadline = clock.now.advanced(by: duration)
        await withTaskGroup(of: Self?.self) { group in
            defer { group.cancelAll() }
            group.addTask { await pressure.first { $0 >= .warning }.map { _ in .empty } }
            group.addTask {
                do { try await clock.sleep(until: deadline, tolerance: nil) } catch { return nil }
                return .rested
            }
            while let event = await group.next(), !Task.isCancelled {
                switch event {
                case .empty?:
                    settle(.empty)
                    return
                case let next?: settle(next)
                case nil: break
                }
            }
        }
    }
}
