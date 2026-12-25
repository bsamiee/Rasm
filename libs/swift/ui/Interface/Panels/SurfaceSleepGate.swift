internal import Concurrency
internal import Desktop
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct SurfaceSleepState: Equatable, Sendable {
    static let awake = Self()

    var session = LoginSession(onConsole: true, locked: false, asleep: false, secureInput: false)
    var staysAboveLockScreen = false
    var isWindowOccluded = false
    var isWindowMiniaturized = false
    var requestedThrottleHz: Int?

    var activity: RenderActivity {
        let isShown = session.onConsole && !session.asleep && (!session.locked || staysAboveLockScreen)
        return isShown && !isWindowOccluded && !isWindowMiniaturized ? requestedThrottleHz.flatMap { $0 > 0 ? .throttled(hz: $0) : nil } ?? .active : .paused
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

    @ObservationIgnored var onFailure: (@MainActor (DesktopError) -> Void)?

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
            ?? Task { @MainActor [weak self] in do throws(DesktopError) { try await LoginSession.changes().forEach { session in self?.setSession(session) } } catch { self?.onFailure?(error) } }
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
        switch next == state ? nil as SurfaceSleepState? : next {
        case let updated?: state = updated
        case nil: break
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
