internal import Concurrency
public import Desktop
public import Foundation
public import Host
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SurfaceMonitoringFailure: Error {
    case session(DesktopError)
    case power(HostError)
}

struct SurfaceSleepState: Equatable, Sendable {
    static let awake = Self()

    var session: LoginSession.Availability = .available
    var isSystemSleeping = false
    var isWindowOccluded = false
    var isWindowMiniaturized = false
    var requestedThrottleHz: Int?

    var activity: RenderActivity {
        switch session {
        case .available where !isSystemSleeping && !isWindowOccluded && !isWindowMiniaturized: requestedThrottleHz.flatMap { $0 > 0 ? .throttled(hz: $0) : nil } ?? .active
        default: .paused
        }
    }
}

@MainActor @Observable final class SurfaceSleepGate {
    private(set) var state: SurfaceSleepState {
        didSet {
            let updated = state.activity
            let transition = updated == oldValue.activity ? nil : updated
            _ = transition.map(broadcast.yield)
        }
    }

    @ObservationIgnored var onFailure: (@MainActor (SurfaceMonitoringFailure) -> Void)?

    @ObservationIgnored private var broadcast = Broadcast<RenderActivity>()
    private var monitorTask: Task<Void, Never>?
    private var observation: WindowObservation?

    init(initialState: SurfaceSleepState = .awake) { state = initialState }

    isolated deinit { performTeardown() }

    var activity: RenderActivity { state.activity }

    func activities() -> AsyncStream<RenderActivity> { broadcast.stream() }

    func startMonitoring() {
        monitorTask =
            monitorTask
            ?? Task { @MainActor [weak self] in
                await withDiscardingTaskGroup { group in
                    group.addTask { [weak self] in
                        do throws(DesktopError) { try await LoginSession.changes().forEach { session in await self?.setSession(session.availability) } } catch { await self?.report(.session(error)) }
                    }
                    group.addTask { [weak self] in
                        do throws(HostError) {
                            try await SystemSleep.powerChanges().forEach { outcome in
                                switch outcome {
                                case .success(let change): await self?.applyPowerChange(change)
                                case .failure(let error): await self?.report(.power(error))
                                }
                            }
                        } catch { await self?.report(.power(error)) }
                    }
                }
            }
    }

    private func applyPowerChange(_ change: SystemSleep.PowerChange) {
        switch Task.isCancelled ? nil as SystemSleep.PowerChange.Message? : change.message {
        case nil, .canSleep?: break
        case .willSleep?: setSystemSleeping(true)
        case .willNotSleep?, .willPowerOn?, .hasPoweredOn?: setSystemSleeping(false)
        }
    }

    private func report(_ failure: SurfaceMonitoringFailure) { onFailure?(failure) }

    func attach(to observer: WindowObserver) {
        applyWindowState(observer.currentState)
        observation = WindowObservation(observer) { [weak self] event, windowState in
            switch event {
            case .willClose: self?.setOccluded(true)
            default: self?.applyWindowState(windowState)
            }
        }
    }

    private func applyWindowState(_ windowState: WindowState) {
        updateState { next in
            next.isWindowOccluded = windowState.isOccluded
            next.isWindowMiniaturized = windowState.isMiniaturized
        }
    }

    func setThrottleHz(_ hz: Int?) { updateState { $0.requestedThrottleHz = hz } }

    func setOccluded(_ isOccluded: Bool) { updateState { $0.isWindowOccluded = isOccluded } }

    func setSession(_ availability: LoginSession.Availability) { updateState { $0.session = availability } }

    func setSystemSleeping(_ isSleeping: Bool) { updateState { $0.isSystemSleeping = isSleeping } }

    private func updateState(_ mutate: (inout SurfaceSleepState) -> Void) {
        var next = state
        mutate(&next)
        switch next == state ? nil as SurfaceSleepState? : next {
        case let updated?: state = updated
        case nil: break
        }
    }

    func stopMonitoring() {
        monitorTask.take()?.cancel()
        observation = nil
        setSystemSleeping(false)
    }

    func performTeardown() {
        stopMonitoring()
        broadcast = Broadcast()
    }
}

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
