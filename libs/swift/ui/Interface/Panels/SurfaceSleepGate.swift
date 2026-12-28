internal import Concurrency
internal import Desktop
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceSleepState: Equatable, Sendable {
    static let awake = Self()

    var session = LoginSession(onConsole: true, locked: false, asleep: false)
    var staysAboveLockScreen = false
    var isWindowOccluded = false
    var isWindowMiniaturized = false
    var requestedThrottleHz: Int?

    var activity: RenderActivity {
        let isShown = session.onConsole && !session.asleep && (!session.locked || staysAboveLockScreen)
        return switch requestedThrottleHz {
        case _ where !isShown || isWindowOccluded || isWindowMiniaturized: .paused
        case let hz? where hz > 0: .throttled(hz: hz)
        case .some, nil: .active
        }
    }
}

@MainActor @Observable final class SurfaceSleepGate {
    private(set) var state: SurfaceSleepState

    @ObservationIgnored var onFailure: (@MainActor (DesktopError) -> Void)?

    @ObservationIgnored private var broadcast = Broadcast<RenderActivity>()
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    @ObservationIgnored private var observation: WindowObservation?

    init(initialState: SurfaceSleepState = .awake) { state = initialState }

    isolated deinit { monitorTask?.cancel() }

    var activity: RenderActivity { state.activity }

    func activities() -> AsyncStream<RenderActivity> { broadcast.stream() }

    func startMonitoring() {
        monitorTask =
            monitorTask
            ?? Task { @MainActor [weak self] in
                do {
                    try Task.checkCancellation()
                    switch Result(catching: { () throws(DesktopError) in try LoginSession.changes() }) {
                    case .success(let changes):
                        try await changes.forEach { session in
                            try Task.checkCancellation()
                            self?.setSession(session)
                        }
                        try Task.checkCancellation()
                        self?.monitorTask = nil
                    case .failure(let error):
                        self?.monitorTask = nil
                        self?.onFailure?(error)
                    }
                } catch { return }
            }
    }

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

    func follow(_ profile: PanelProfile) { updateState { ($0.requestedThrottleHz, $0.staysAboveLockScreen) = (profile.renderThrottleHz, profile.staysAboveLockScreen) } }

    func setOccluded(_ isOccluded: Bool) { updateState { $0.isWindowOccluded = isOccluded } }

    func setSession(_ session: LoginSession) { updateState { $0.session = session } }

    private func updateState(_ mutate: (inout SurfaceSleepState) -> Void) {
        var next = state
        mutate(&next)
        let previous = state.activity
        state = next
        switch next.activity {
        case previous: break
        case let activity: broadcast.yield(activity)
        }
    }

    func stopMonitoring() {
        monitorTask.take()?.cancel()
        observation = nil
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
