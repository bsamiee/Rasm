internal import Concurrency
internal import Desktop
internal import Observation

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

    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var observation: WindowObservation?
    @ObservationIgnored private var onActivity: (@MainActor (RenderActivity) -> Void)?

    init(initialState: SurfaceSleepState = .awake) { state = initialState }

    isolated deinit { monitor?.cancel() }

    var activity: RenderActivity { state.activity }

    func startMonitoring() {
        monitor =
            monitor
            ?? Task { @MainActor [weak self] in
                switch Result(catching: { () throws(DesktopError) in try LoginSession.changes() }) {
                case .success(let readings):
                    await readings.prefix { _ in !Task.isCancelled }.forEach { reading in self?.receive(reading) }
                    self?.monitor = Task.isCancelled ? self?.monitor : nil
                case .failure(let error) where !Task.isCancelled:
                    self?.monitor = nil
                    self?.onFailure?(error)
                case .failure: ()
                }
            }
    }

    func attach(to observer: WindowObserver, onActivity: (@MainActor (RenderActivity) -> Void)? = nil) {
        self.onActivity = onActivity
        observation = WindowObservation(observer) { [weak self] event, windowState in event == .willClose ? self?.setOccluded(true) : self?.applyWindowState(windowState) }
        applyWindowState(observer.currentState)
    }

    func stopMonitoring() {
        monitor.take()?.cancel()
        (observation, onActivity) = (nil, nil)
    }

    func follow(_ profile: PanelProfile) { updateState { next in (next.requestedThrottleHz, next.staysAboveLockScreen) = (profile.renderThrottleHz, profile.staysAboveLockScreen) } }
    func setOccluded(_ isOccluded: Bool) { updateState { next in next.isWindowOccluded = isOccluded } }
    func setSession(_ session: LoginSession) { updateState { next in next.session = session } }

    private func receive(_ reading: Result<LoginSession, DesktopError>) {
        switch reading {
        case _ where Task.isCancelled: ()
        case .success(let session): setSession(session)
        case .failure(let error): onFailure?(error)
        }
    }

    private func applyWindowState(_ windowState: WindowState) {
        updateState { next in (next.isWindowOccluded, next.isWindowMiniaturized) = (!windowState.isVisible || windowState.isOccluded, windowState.isMiniaturized) }
    }

    private func updateState(_ mutate: (inout SurfaceSleepState) -> Void) {
        var next = state
        mutate(&next)
        let activity = state.activity
        switch next {
        case state: return
        default: state = next
        }
        switch next.activity {
        case activity: ()
        case let changed: onActivity?(changed)
        }
    }
}
