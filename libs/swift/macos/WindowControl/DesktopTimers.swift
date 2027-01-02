internal import AppKit
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import Desktop
internal import Foundation
internal import Interface
internal import Logging
internal import SwiftUI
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
            let held = running[timer].flatMap { entry in entry.request.matches(next) ? entry : nil }
            running[timer] = held ?? restart(timer, for: next, start)
        }
    }

    private func restart(_ timer: DesktopTimer, for request: Request, _ start: (DesktopTimer, Duration, UUID) -> Task<Void, Never>?) -> (request: Request, id: UUID, task: Task<Void, Never>)? {
        running[timer]?.task.cancel()
        let id = UUID()
        return start(timer, request.delay, id).map { task in (request, id, task) }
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
            case .edgeReveal, .hoverFocus, .placementExpiry:
                Task { [weak self, clock, deadline = clock.now.advanced(by: delay)] in
                    do { try await clock.sleep(until: deadline, tolerance: nil) } catch { return }
                    await self?.fire(timer, id)
                }
            }
        }
    }

    private func request(for timer: DesktopTimer) -> DesktopTimers.Request {
        switch timer {
        case .edgeReveal(let id): .init(window: state.windows[id], delay: state.policy.edgeHiding.hoverRevealDebounce)
        case .hoverFocus(let id): .init(window: state.windows[id], delay: state.policy.hoverFocus?.delay ?? .zero)
        case .placementExpiry: .init(delay: state.policy.windowReadinessTimeout)
        case .stripMotion: .init()
        }
    }

    private func fire(_ timer: DesktopTimer, _ id: UUID) async {
        let target = timers.request(for: timer, id)?.window
        let (front, spaces) = (state.frontmost, state.activeSpaceByDisplay)
        let isHit = await isHovered(timer.is(\.hoverFocus) ? target : nil)
        await observe {
            let isDue = timers.request(for: timer, id) != nil && state.timers.contains(timer)
            let live = target.flatMap(state.current)
            let events: [DesktopEvent]
            switch (timer, live) {
            case _ where !isDue: events = []
            case (.edgeReveal, let window?): events = [.edgeRevealDue(window: window)]
            case (.hoverFocus, let window?):
                let isSettled = state.hover == HoveredWindow(window: window.id, spaces: spaces) && state.activeSpaceByDisplay == spaces && state.frontmost == front
                let isReachable = isSettled && isHit && state.projectedTarget(window) != nil
                events = [.hoverFocusDue(window: window, isReachable: isReachable)]
            case (.placementExpiry(let revision), _):
                let observed =
                    switch (session, state.pendingWorkspacePlacement) {
                    case (let session?, let placement?): await windowObservations(in: session, pending: placement)
                    case (_, _): [DesktopEvent]()
                    }
                events = observed + [.workspacePlacementExpired(revision: revision)]
            case (.edgeReveal, nil), (.hoverFocus, nil), (.stripMotion, _): events = []
            }
            timers.finish(timer, id)
            await apply(observations: events)
        }
    }

    private func isHovered(_ target: WindowSnapshot?) async -> Bool {
        do throws(WindowControlError) {
            return switch target {
            case let target?: try await activeOperations?.hover(target, state.frontmostPID) == true
            case nil: false
            }
        } catch {
            logger.warning("Pointer focus is unavailable", error: error)
            return false
        }
    }

    private func animate(_ motion: StripMotion, of key: LogicalWorkspaceKey) -> Task<Void, Never> {
        Task { @MainActor [weak self, clock] in
            let display = motion.display
            let active = motion.duration > 0 && motion.duration < Double(Int64.max) && display.configuration.isCurrentAttachment && display.id.screen != nil
            let pacing = active ? FrameMotion.system(.eased(.linear, over: .seconds(motion.duration))) : .instant
            let frames = pacing.steps(on: display.id, clock: clock)
            _ = await chain(frames, [1.0].async).prefix { _ in !Task.isCancelled }.first { @Sendable [weak self] progress in
                let elapsed = progress * motion.duration
                await self?.dispatch(.stripMotionTick(workspace: key, motion: motion, elapsed: elapsed))
                return display.isRetired
            }
        }
    }
}
