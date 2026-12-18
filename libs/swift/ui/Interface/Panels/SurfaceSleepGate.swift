internal import Concurrency
internal import Desktop
public import Foundation
internal import Host
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

struct SurfaceSleepState: Equatable, Sendable {
    var session: LoginSession.Availability = .available
    var isSystemSleeping = false
    var isWindowOccluded = false
    var isWindowMiniaturized = false
    var requestedThrottleHz: Int?

    static let awake = Self()

    var activity: RenderActivity {
        switch session {
        case .available where !isSystemSleeping && !isWindowOccluded && !isWindowMiniaturized: requestedThrottleHz.flatMap { $0 > 0 ? .throttled(hz: $0) : nil } ?? .active
        default: .paused
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable final class SurfaceSleepGate {
    private(set) var state: SurfaceSleepState {
        didSet {
            let updated = state.activity
            switch updated == activity {
            case true: break
            case false:
                activity = updated
                broadcast.yield(updated)
            }
        }
    }

    private(set) var activity: RenderActivity
    private(set) var lastPowerError: HostError?

    @ObservationIgnored private var broadcast = Broadcast<RenderActivity>()
    private var monitorTask: Task<Void, Never>?
    private var observation: WindowObservation?

    init(initialState: SurfaceSleepState = .awake) {
        state = initialState
        activity = initialState.activity
    }

    isolated deinit { performTeardown() }

    func activities() -> AsyncStream<RenderActivity> { broadcast.stream() }

    func startMonitoring() {
        monitorTask =
            monitorTask
            ?? Task { @MainActor [weak self] in
                await withDiscardingTaskGroup { group in
                    group.addTask { [weak self] in await LoginSession.changes().forEach { session in await self?.setSession(session.availability) } }
                    group.addTask { [weak self] in
                        await SystemSleep.powerChanges().forEach { outcome in
                            switch outcome {
                            case .success(let change): await self?.applyPowerChange(change)
                            case .failure(let error): await self?.recordPowerFailure(error)
                            }
                        }
                    }
                }
            }
    }

    func stopMonitoring() {
        monitorTask.take()?.cancel()
        observation = nil
        setSystemSleeping(false)
    }

    func attach(to observer: WindowObserver) {
        applyWindowState(observer.state)
        observation = WindowObservation(observer) { [weak self] event, windowState in
            switch event {
            case .willClose: self?.setOccluded(true)
            default: self?.applyWindowState(windowState)
            }
        }
    }

    func performTeardown() {
        stopMonitoring()
        broadcast = Broadcast()
    }

    func setThrottleHz(_ hz: Int?) { state.requestedThrottleHz = hz }

    func setOccluded(_ isOccluded: Bool) { state.isWindowOccluded = isOccluded }

    func setSession(_ availability: LoginSession.Availability) { state.session = availability }

    func setSystemSleeping(_ isSleeping: Bool) { state.isSystemSleeping = isSleeping }

    private func recordPowerFailure(_ error: HostError) { lastPowerError = error }

    private func applyWindowState(_ windowState: WindowState) {
        var next = state
        next.isWindowOccluded = windowState.isOccluded
        next.isWindowMiniaturized = windowState.isMiniaturized
        state = next
    }

    private func applyPowerChange(_ change: SystemSleep.PowerChange) {
        switch (Task.isCancelled, change.message) {
        case (true, _), (false, .canSleep): break
        case (false, .willSleep): setSystemSleeping(true)
        case (false, .willNotSleep), (false, .willPowerOn), (false, .hasPoweredOn): setSystemSleeping(false)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct PausedTimelineSchedule<Base: TimelineSchedule>: TimelineSchedule {
    let base: Base
    let isPaused: Bool

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnySequence<Date> { isPaused ? AnySequence(CollectionOfOne(startDate)) : AnySequence(base.entries(from: startDate, mode: mode)) }
}

extension PausedTimelineSchedule: Sendable where Base: Sendable {}

public struct ActivityTimelineView<Schedule: TimelineSchedule, Content: View>: View {
    @Environment(\.renderActivity) private var renderActivity

    private let schedule: Schedule
    private let content: (TimelineViewDefaultContext) -> Content

    public init(_ schedule: Schedule, @ContentBuilder content: @escaping (TimelineViewDefaultContext) -> Content) {
        self.schedule = schedule
        self.content = content
    }

    public var body: some View { TimelineView(PausedTimelineSchedule(base: schedule, isPaused: renderActivity.isPaused), content: content) }
}
