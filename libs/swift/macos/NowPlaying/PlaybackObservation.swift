private import AppKit
public import Applications
private import AsyncAlgorithms
private import Concurrency
private import Encoding
internal import Foundation
private import Host
private import Processes

// --- [TYPES] ---------------------------------------------------------------------------

extension Playback.Player {
    struct Sample: Sendable {
        let playback: Playback
        let uncertainty: TimeInterval

        func continues(_ previous: Self) -> Bool {
            var current = playback
            let measured = exchange(&current.position, with: previous.playback.position)
            let continuous =
                switch (previous.playback.position, measured) {
                case (nil, nil): true
                case (let anchor?, let reading?) where anchor.rate == reading.rate:
                    (anchor.rate == 0 || reading.date >= anchor.date)
                        && previous.playback.elapsed(at: reading.date).map { abs($0 - reading.seconds) <= abs(reading.rate) * (previous.uncertainty + uncertainty) } == true
                default: false
                }
            return continuous && previous.playback == current
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Playback.Player {
    public func states(includingArtwork: Bool = true, within timeout: Duration = .seconds(5)) -> some AsyncSequence<Result<Playback?, ApplicationError>, Never> & Sendable {
        PerIterator { [self] in
            let ended = Deferred<Void, Never>()
            let events = invalidations(within: timeout, ending: ended).prefix { _ in !Task.isCancelled && !ended.isResolved }
            let readings = events.reductions((revision: UInt.zero, result: Result<Sample?, ApplicationError>.success(nil))) { previous, revision in
                let cached = previous.result.success.flatMap(\.self)?.playback
                let result = await Task.race(
                    { await Result { () async throws(ApplicationError) in try await sample(includingArtwork: includingArtwork, reusing: cached, within: timeout) } },
                    against: { await ended.outcome()?.map { _ in .failure(.notRunning) } })
                return (revision, result)
            }
            return readings.prefix { reading in !Task.isCancelled && !ended.isResolved && reading.result.failure != .notRunning && !application.isTerminated }.removeDuplicates { earlier, later in
                switch (earlier.result, later.result) {
                case (.success(nil), .success(nil)): true
                case (.success(let previous?), .success(let current?)): earlier.revision == later.revision && current.continues(previous)
                default: false
                }
            }.map { $0.result.map { $0?.playback } }
        }
    }

    private func invalidations(within timeout: Duration, ending ended: Deferred<Void, Never>) -> ThrowingStream<UInt, Never> {
        ThrowingStream(bufferingPolicy: .bufferingNewest(1)) { [self] output in
            let name: Notification.Name =
                switch source {
                case .music: .init("\(source.bundleIdentifier).playerInfo")
                case .spotify: .init("\(source.bundleIdentifier).PlaybackStateChanged")
                }
            let notifications = DistributedNotificationCenter.notifications(named: [name]) { _ in false }
            let process = application.process
            let commands = Self.changes.stream(bufferingNewest: .max, coalescingBy: { $0 == process }).filter { $0.element == process }.map { _ in () }
            let workspace = NSWorkspace.shared.notificationCenter
            let wake = workspace.signals(of: NSWorkspace.self, for: .didWake)
            let active = workspace.signals(of: NSWorkspace.self, for: .sessionDidBecomeActive)
            let clock = NotificationCenter.default.signals(of: Date.self, for: .systemClockDidChange)
            let opening = ThrowingStream<Bool, Never> { [application] start in
                @Sendable func launched() async -> Bool { await application.wait(for: \.isFinishedLaunching, equals: true) }
                let ready = application.isFinishedLaunching ? true : await Task.withDeadline(in: timeout, clock: ContinuousClock(), launched)
                switch ready {
                case let finished?: start.yield(finished)
                case nil:
                    start.yield(true)
                    start.yield(await launched())
                }
            }
            let refreshes = merge(opening.filter { $0 }, merge(commands, wake, merge(active, clock)).map { _ in true })
            let revisions = merge(notifications, refreshes).reductions(UInt.zero) { revision, refresh in refresh ? revision &+ 1 : revision }
            async let _: Void = revisions.forEach { output.yield($0) }
            _ = await application.waitForExit()
            ended.resolve()
        }
    }
}
