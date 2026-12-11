internal import Desktop
internal import Errors
public import Foundation
internal import Host
public import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SessionAvailability: Equatable, Sendable {
    case available
    case notOnConsole
    case screenLocked
    case displayAsleep

    public var allowsRendering: Bool {
        self == .available
    }

    init(_ availability: LoginSession.Availability) {
        self =
            switch availability {
                case .available: .available
                case .notOnConsole: .notOnConsole
                case .screenLocked: .screenLocked
                case .displayAsleep: .displayAsleep
            }
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SystemMonitorDiagnostic: Equatable, Hashable, Sendable {
    public let domain: String
    public let reason: String
    public let message: String
}

public struct SurfaceSleepState: Equatable, Sendable {
    public var session: SessionAvailability
    public var isSystemSleeping: Bool
    public var isWindowOccluded: Bool
    public var isWindowMiniaturized: Bool
    public var requestedThrottleHz: Int?

    public static let awake = Self()

    public init(
        session: SessionAvailability = .available,
        isSystemSleeping: Bool = false,
        isWindowOccluded: Bool = false,
        isWindowMiniaturized: Bool = false,
        requestedThrottleHz: Int? = nil,
    ) {
        self.session = session
        self.isSystemSleeping = isSystemSleeping
        self.isWindowOccluded = isWindowOccluded
        self.isWindowMiniaturized = isWindowMiniaturized
        self.requestedThrottleHz = requestedThrottleHz
    }

    public func resolveRenderActivity() -> RenderActivity {
        switch (!session.allowsRendering || isSystemSleeping || isWindowOccluded || isWindowMiniaturized, requestedThrottleHz) {
            case (true, _): .paused
            case (false, let hz?) where hz > 0: .throttled(hz: hz)
            case (false, _): .active
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class SurfaceSleepGate {
    public private(set) var state: SurfaceSleepState {
        didSet {
            let next = state.resolveRenderActivity()
            guard next != activity else { return }
            activity = next
            broadcast.yield(next)
        }
    }

    public private(set) var activity: RenderActivity
    public private(set) var lastPowerAllowanceDiagnostic: SystemMonitorDiagnostic?

    private let broadcast = EventBroadcast<RenderActivity>()
    private var monitorTask: Task<Void, Never>?
    private var windowToken: WindowObservationToken?
    private weak var observedWindowObserver: WindowObserver?

    public init(initialState: SurfaceSleepState? = nil) {
        let seed = initialState ?? SurfaceSleepState(session: SessionAvailability(LoginSession.current().availability))
        self.state = seed
        self.activity = seed.resolveRenderActivity()
    }

    isolated deinit {
        performTeardown()
    }

    public func activities() -> AsyncStream<RenderActivity> {
        broadcast.stream()
    }

    public func startMonitoring() {
        guard monitorTask == nil else { return }
        monitorTask = Task { @MainActor [weak self] in
            await withDiscardingTaskGroup { group in
                group.addTask { [weak self] in
                    for await session in LoginSession.changes() {
                        guard !Task.isCancelled else { return }
                        let mapped = SessionAvailability(session.availability)
                        await self?.applySession(mapped)
                    }
                }
                group.addTask { [weak self] in
                    for await outcome in SystemSleep.powerChanges() {
                        guard !Task.isCancelled else { return }
                        switch outcome {
                            case .success(let change):
                                await self?.applyPowerChange(change)
                            case .failure(let error):
                                await self?.recordPowerFailure(error)
                        }
                    }
                }
            }
        }
    }

    public func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
        detachWindowObserver()
    }

    public func attach(to observer: WindowObserver) {
        detachWindowObserver()
        observedWindowObserver = observer
        applyWindowState(observer.state)
        windowToken = observer.addHandler { [weak self] event, windowState in
            guard let self else { return }
            switch event {
                case .willClose:
                    setOccluded(true)
                default:
                    applyWindowState(windowState)
            }
        }
    }

    public func performTeardown() {
        stopMonitoring()
        broadcast.finishAll()
    }

    public func setThrottleHz(_ hz: Int?) {
        state.requestedThrottleHz = hz
    }

    public func setOccluded(_ isOccluded: Bool) {
        state.isWindowOccluded = isOccluded
    }

    public func setSession(_ availability: SessionAvailability) {
        state.session = availability
    }

    public func setSystemSleeping(_ isSleeping: Bool) {
        state.isSystemSleeping = isSleeping
    }

    private func applySession(_ availability: SessionAvailability) {
        state.session = availability
    }

    private func recordPowerFailure(_ error: DomainError<HostReason>) {
        lastPowerAllowanceDiagnostic = SystemMonitorDiagnostic(
            domain: (error as NSError).domain,
            reason: error.reason.wireCase.label,
            message: error.localizedDescription,
        )
    }

    private func applyWindowState(_ windowState: WindowState) {
        state.isWindowOccluded = windowState.isOccluded
        state.isWindowMiniaturized = windowState.isMiniaturized
    }

    private func applyPowerChange(_ change: SystemSleep.PowerChange) {
        switch change.message {
            case .canSleep:
                allowPowerChange(change)
            case .willSleep:
                state.isSystemSleeping = true
                allowPowerChange(change)
            case .willNotSleep, .willPowerOn, .hasPoweredOn:
                state.isSystemSleeping = false
        }
    }

    private func detachWindowObserver() {
        if let observedWindowObserver, let windowToken {
            observedWindowObserver.removeHandler(windowToken)
        }
        windowToken = nil
        observedWindowObserver = nil
    }

    private func allowPowerChange(_ change: SystemSleep.PowerChange) {
        do throws(DomainError<HostReason>) {
            try change.allow()
        } catch {
            recordPowerFailure(error)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct PausedTimelineSchedule<Base: TimelineSchedule>: TimelineSchedule {
    private let base: Base
    private let isPaused: Bool

    public init(base: Base, isPaused: Bool) {
        self.base = base
        self.isPaused = isPaused
    }

    public func entries(from startDate: Date, mode: TimelineScheduleMode) -> AnySequence<Date> {
        isPaused ? AnySequence(CollectionOfOne(startDate)) : AnySequence(base.entries(from: startDate, mode: mode))
    }
}

extension PausedTimelineSchedule: Sendable where Base: Sendable {}

public struct ActivityTimelineView<Schedule: TimelineSchedule, Content: View>: View {
    @Environment(\.renderActivity) private var renderActivity

    private let schedule: Schedule
    private let content: (TimelineViewDefaultContext) -> Content

    public init(
        _ schedule: Schedule,
        @ContentBuilder content: @escaping (TimelineViewDefaultContext) -> Content,
    ) {
        self.schedule = schedule
        self.content = content
    }

    public var body: some View {
        TimelineView(PausedTimelineSchedule(base: schedule, isPaused: renderActivity.isPaused), content: content)
    }
}

extension View {
    public func surfaceSleepGate(_ gate: SurfaceSleepGate) -> some View {
        renderActivity(gate.activity)
    }
}
