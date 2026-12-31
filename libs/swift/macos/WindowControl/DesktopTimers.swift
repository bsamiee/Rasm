internal import AppKit
internal import Clocks
internal import Concurrency
internal import Desktop
internal import Foundation
internal import Interface
internal import Logging
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

final class DesktopTimers {
    struct Request {
        var window: WindowSnapshot?
        var delay = Duration.zero

        func matches(_ other: Self) -> Bool { delay == other.delay && (window.map { window in other.window.map(window.matches) == true } ?? (other.window == nil)) }
    }

    private var running: [DesktopTimer: (request: Request, id: UUID, task: Task<Void, Never>)] = [:]

    deinit { running.values.forEach { entry in entry.task.cancel() } }

    func schedule(_ wanted: Set<DesktopTimer>, request: (DesktopTimer) -> Request, start: (DesktopTimer, Duration, UUID) -> Task<Void, Never>?) {
        running.keys.filter { timer in !wanted.contains(timer) }.forEach { timer in running.removeValue(forKey: timer)?.task.cancel() }
        wanted.forEach { timer in
            let next = request(timer)
            switch running[timer] {
            case let prior? where prior.request.matches(next): ()
            case let prior:
                prior?.task.cancel()
                let id = UUID()
                running[timer] = start(timer, next.delay, id).map { task in (next, id, task) }
            }
        }
    }

    func request(for timer: DesktopTimer, _ id: UUID) -> Request? { running[timer].flatMap { entry in entry.id == id && !Task.isCancelled ? entry.request : nil } }

    func finish(_ timer: DesktopTimer, _ id: UUID) { running[timer] = running[timer].flatMap { entry in entry.id == id ? nil : entry } }

    func cancel() -> [Task<Void, Never>] {
        let tasks = exchange(&running, with: [:]).values.map(\.task)
        tasks.forEach { task in task.cancel() }
        return tasks
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension WindowController {
    func schedule() {
        timers.schedule(stop.isResolved ? [] : state.timers, request: request(for:)) { timer, delay, id in
            switch timer {
            case .stripMotion(let key, _): (supplied == nil ? state.layoutWorkspaces[key]?.stripMotion : nil).map { motion in animate(motion, of: key) }
            case .stashReveal, .hoverFocus, .placementExpiry:
                Task { [weak self, clock, deadline = clock.now.advanced(by: delay)] in
                    do { try await clock.sleep(until: deadline, tolerance: nil) } catch { return }
                    await self?.fire(timer, id)
                }
            }
        }
    }

    private func request(for timer: DesktopTimer) -> DesktopTimers.Request {
        switch timer {
        case .stashReveal(let id): .init(window: state.windows[id], delay: state.policy.stash.hoverRevealDebounce)
        case .hoverFocus(let id): .init(window: state.windows[id], delay: state.policy.hoverFocus?.delay ?? .zero)
        case .placementExpiry: .init(delay: state.policy.windowReadinessTimeout)
        case .stripMotion: .init()
        }
    }

    private func fire(_ timer: DesktopTimer, _ id: UUID) async {
        let target = timers.request(for: timer, id)?.window
        let (front, spaces) = (state.frontmost, state.activeSpaceByDisplay)
        let isHit =
            switch (timer, target) {
            case (.hoverFocus, let target?): await isHovered(target)
            default: false
            }
        await observe {
            let isDue = timers.request(for: timer, id) != nil && state.timers.contains(timer)
            let live = target.flatMap(state.current)
            let events: [DesktopEvent]
            switch (timer, live) {
            case _ where !isDue: events = []
            case (.stashReveal, let window?): events = [.stashRevealDue(window: window)]
            case (.hoverFocus, let window?):
                let isSettled = state.hover == HoveredWindow(window: window.id, spaces: spaces) && state.activeSpaceByDisplay == spaces && state.frontmost == front
                let isReachable = isSettled && isHit && state.projectedTarget(window) != nil
                events = [.hoverFocusDue(window: window, isReachable: isReachable)]
            case (.placementExpiry(let revision), _):
                let observed =
                    switch (session, state.pendingWorkspacePlacement) {
                    case (let session?, let placement?): await windowObservations(in: session, pending: placement)
                    default: [DesktopEvent]()
                    }
                events = observed + [.workspacePlacementExpired(revision: revision)]
            case (.stashReveal, nil), (.hoverFocus, nil), (.stripMotion, _): events = []
            }
            timers.finish(timer, id)
            await apply(observations: events)
        }
    }

    private func isHovered(_ target: WindowSnapshot) async -> Bool {
        do throws(WindowControlError) { return try await activeOperations?.hover(target, state.frontmostPID) == true } catch {
            logger.warning("Pointer focus is unavailable", error: error)
            return false
        }
    }

    private func animate(_ motion: StripMotion, of key: LogicalWorkspaceKey) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            let paced = motion.display.configuration.isCurrentAttachment && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            switch paced ? motion.display.id.screen : nil {
            case let screen?:
                let (ticks, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let pacer = FramePacer { tick in _ = continuation.yield(tick.elapsed) }
                pacer.attach(to: screen)
                defer {
                    pacer.stop()
                    continuation.finish()
                }
                _ = await ticks.first { @Sendable [weak self] elapsed in
                    let retired = motion.display.isRetired
                    await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: elapsed))
                    return retired || elapsed >= motion.duration || Task.isCancelled
                }
            case nil: await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: motion.duration))
            }
        }
    }
}
