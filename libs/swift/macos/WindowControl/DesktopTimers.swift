internal import AppKit
internal import Clocks
internal import Concurrency
internal import Desktop
internal import Foundation
internal import Interface
internal import Logging
internal import Processes
internal import Tagged
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

final class DesktopTimers {
    struct Request {
        var window: WindowSnapshot?
        var delay = Duration.zero

        func matches(_ other: Self) -> Bool {
            delay == other.delay && (window.map { window in other.window.map(window.matches) == true } ?? (other.window == nil))
        }
    }

    private var running: [DesktopTimer: (request: Request, id: UUID, task: Task<Void, Never>)] = [:]

    deinit { running.values.forEach { entry in entry.task.cancel() } }

    func schedule(_ wanted: [DesktopTimer: Request], start: (DesktopTimer, Request, UUID) -> Task<Void, Never>) {
        let stale = running.filter { timer, entry in wanted[timer].map(entry.request.matches) != true }
        stale.values.forEach { entry in entry.task.cancel() }
        running = running.filter { timer, _ in stale[timer] == nil }
        wanted.filter { timer, _ in running[timer] == nil }.forEach { timer, request in
            let id = UUID()
            running[timer] = (request, id, start(timer, request, id))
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
        let wanted = stop.isResolved ? [] : state.timers
        timers.schedule(Dictionary(uniqueKeysWithValues: wanted.map { timer in (timer, request(for: timer)) })) { timer, request, id in
            switch timer {
            case .stripMotion(let key, _): (supplied == nil ? state.layoutWorkspaces[key]?.stripMotion : nil).map { motion in animate(motion, of: key) } ?? Task {}
            case .stashReveal, .hoverFocus, .placementExpiry:
                Task { [weak self, clock] in
                    do { try await clock.sleep(for: request.delay) } catch { return }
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
        let request = timers.request(for: timer, id)
        let (front, spaces) = (state.frontmost, state.activeSpaceByDisplay)
        let isHit =
            switch (timer, request?.window) {
            case (.hoverFocus, let target?): await isHovered(target)
            default: false
            }
        await observe {
            let isDue = timers.request(for: timer, id) != nil && state.timers.contains(timer)
            let live = request?.window.flatMap(state.current)
            let events: [DesktopEvent]
            switch (timer, live) {
            case _ where !isDue: events = []
            case (.stashReveal, let window?): events = [.stashRevealDue(window: window)]
            case (.hoverFocus, let window?):
                let isSettled = state.hover == HoveredWindow(window: window.id, spaces: spaces) && state.activeSpaceByDisplay == spaces && state.frontmost == front
                let isReachable = isSettled && isHit && !state.isParked(window.id) && state.isProjectedVisible(window) && window.process?.hasExited != true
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
        do throws(WindowControlError) { return try await operations().hover(target, state.frontmostPID) } catch {
            logger.warning("Pointer focus is unavailable", error: error)
            return false
        }
    }

    private func animate(_ motion: StripMotion, of key: LogicalWorkspaceKey) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            switch NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : motion.display.id.screen {
            case let screen?:
                let (ticks, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let pacer = FramePacer { tick in _ = continuation.yield(tick.elapsed) }
                pacer.attach(to: screen)
                defer {
                    pacer.stop()
                    continuation.finish()
                }
                await ticks.filter { _ in !motion.display.isRetired }.forEach { elapsed in await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: elapsed)) }
            case nil: await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: motion.duration))
            }
        }
    }
}
