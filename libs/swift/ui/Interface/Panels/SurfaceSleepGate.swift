internal import Concurrency
internal import DarwinC.IOMessage
internal import Desktop
internal import Encoding
public import Foundation
internal import Host
public import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

package enum SessionAvailability: Equatable, Sendable {
    case available
    case notOnConsole
    case screenLocked
    case displayAsleep

    public var allowsRendering: Bool { self == .available }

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

package struct SystemMonitorDiagnostic: Equatable, Hashable, Sendable {
    public let domain: String
    public let reason: String
    public let message: String
}

package struct SurfaceSleepState: Equatable, Sendable {
    public var session: SessionAvailability
    public var isSystemSleeping: Bool
    public var isWindowOccluded: Bool
    public var isWindowMiniaturized: Bool
    public var requestedThrottleHz: Int?

    public static let awake = Self()

    public init(session: SessionAvailability = .available, isSystemSleeping: Bool = false, isWindowOccluded: Bool = false, isWindowMiniaturized: Bool = false, requestedThrottleHz: Int? = nil) {
        self.session = session
        self.isSystemSleeping = isSystemSleeping
        self.isWindowOccluded = isWindowOccluded
        self.isWindowMiniaturized = isWindowMiniaturized
        self.requestedThrottleHz = requestedThrottleHz
    }

    public func resolveRenderActivity() -> RenderActivity {
        switch session {
        case .available where !isSystemSleeping && !isWindowOccluded && !isWindowMiniaturized: requestedThrottleHz.flatMap { $0 > 0 ? .throttled(hz: $0) : nil } ?? .active
        default: .paused
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable package final class SurfaceSleepGate {
    public private(set) var state: SurfaceSleepState {
        didSet {
            let next = state.resolveRenderActivity()
            switch next {
            case activity: break
            default:
                activity = next
                broadcast.yield(next)
            }
        }
    }

    public private(set) var activity: RenderActivity
    public private(set) var lastPowerAllowanceDiagnostic: SystemMonitorDiagnostic?

    @ObservationIgnored private var broadcast = Broadcast<RenderActivity>()
    private var monitorTask: Task<Void, Never>?
    private var windowToken: Tagged<WindowObserver, UUID>?
    private weak var observedWindowObserver: WindowObserver?

    public init(initialState: SurfaceSleepState? = nil) {
        let seed = initialState ?? SurfaceSleepState(session: SessionAvailability(LoginSession.current().availability))
        self.state = seed
        self.activity = seed.resolveRenderActivity()
    }

    isolated deinit { performTeardown() }

    public func activities() -> AsyncStream<RenderActivity> { broadcast.stream() }

    public func startMonitoring() {
        monitorTask =
            monitorTask
            ?? Task { @MainActor [weak self] in
                await withDiscardingTaskGroup { group in
                    group.addTask { [weak self] in await LoginSession.changes().forEach { session in await self?.setSession(SessionAvailability(session.availability)) } }
                    group.addTask { [weak self] in
                        await SystemSleep.powerChanges(acknowledgment: .manual).forEach { outcome in
                            switch outcome {
                            case .success(let change): await self?.applyPowerChange(change)
                            case .failure(let error): await self?.recordPowerFailure(error)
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

    package func attach(to observer: WindowObserver) {
        detachWindowObserver()
        observedWindowObserver = observer
        applyWindowState(observer.state)
        windowToken = observer.addHandler { [weak self] event, windowState in
            switch event {
            case .willClose: self?.setOccluded(true)
            default: self?.applyWindowState(windowState)
            }
        }
    }

    public func performTeardown() {
        stopMonitoring()
        broadcast = Broadcast()
    }

    public func setThrottleHz(_ hz: Int?) { state.requestedThrottleHz = hz }

    public func setOccluded(_ isOccluded: Bool) { state.isWindowOccluded = isOccluded }

    public func setSession(_ availability: SessionAvailability) { state.session = availability }

    public func setSystemSleeping(_ isSleeping: Bool) { state.isSystemSleeping = isSleeping }

    private func recordPowerFailure(_ error: DomainError<HostReason>) {
        lastPowerAllowanceDiagnostic = SystemMonitorDiagnostic(domain: (error as NSError).domain, reason: error.reason.wireCase.label, message: error.localizedDescription)
    }

    private func applyWindowState(_ windowState: WindowState) {
        var next = state
        next.isWindowOccluded = windowState.isOccluded
        next.isWindowMiniaturized = windowState.isMiniaturized
        state = next
    }

    private func applyPowerChange(_ change: SystemSleep.PowerChange) {
        switch change.message {
        case .canSleep: allowPowerChange(change)
        case .willSleep:
            state.isSystemSleeping = true
            allowPowerChange(change)
        case .willNotSleep, .willPowerOn, .hasPoweredOn: state.isSystemSleeping = false
        }
    }

    private func detachWindowObserver() {
        windowToken.take().map { observedWindowObserver?.removeHandler($0) }
        observedWindowObserver = nil
    }

    private func allowPowerChange(_ change: SystemSleep.PowerChange) { do throws(DomainError<HostReason>) { try change.allow() } catch { recordPowerFailure(error) } }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

package struct PausedTimelineSchedule<Base: TimelineSchedule>: TimelineSchedule {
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

    public init(_ schedule: Schedule, @ContentBuilder content: @escaping (TimelineViewDefaultContext) -> Content) {
        self.schedule = schedule
        self.content = content
    }

    public var body: some View { TimelineView(PausedTimelineSchedule(base: schedule, isPaused: renderActivity.isPaused), content: content) }
}

extension View { package func surfaceSleepGate(_ gate: SurfaceSleepGate) -> some View { renderActivity(gate.activity) } }
