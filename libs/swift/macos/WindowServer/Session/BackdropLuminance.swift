public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import Desktop
internal import MacOSSPI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class BackdropLuminanceView: NSView {
    public let values: AsyncStream<Double>
    private let silenceTimeout: Duration
    private let reports: LuminanceReports
    private let probe: CABackdropLayer?
    private var silence: SilenceWatch
    private var watch: Task<Void, Never>?

    public init(interval: Duration = .milliseconds(250), region: CGRect = .zero, restartLimit: Int? = nil, silenceTimeout: Duration? = nil, scale: Double = 0.5, opacity: Float = 0.01) {
        let (values, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let available = scale.isFinite && scale > 0 && (0...1).contains(opacity) && OverlaySurface.capabilities.contains(.backdropLuminance)
        let filter = available ? makeLayerFilter(ca_filter_color_matrix(), numbers: [:], mask: nil) : nil
        self.values = values
        let fallback = max(.milliseconds(500), interval * 4)
        let timeout = max(interval, silenceTimeout ?? fallback)
        self.silenceTimeout = timeout > .zero ? timeout : fallback
        silence = restartLimit.map(SilenceWatch.init(limit:)) ?? SilenceWatch()
        reports = LuminanceReports(continuation)
        probe = filter.map { filter in
            let probe = CABackdropLayer()
            (probe.enabled, probe.windowServerAware, probe.allowsFilteredLuma) = (true, true, true)
            (probe.scale, probe.groupName, probe.opacity) = (scale, UUID().uuidString, opacity)
            (probe.lumaUpdateRate, probe.lumaSubrect) = (max(.zero, interval) / .seconds(1), region)
            probe.filters = [filter]
            return probe
        }
        super.init(frame: .zero)
        wantsLayer = probe != nil
        (probe == nil ? reports : nil)?.finish()
    }

    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        watch?.cancel()
        track(in: nil)
        reports.finish()
    }

    public override func hitTest(_: NSPoint) -> NSView? { nil }

    public override func layout() {
        super.layout()
        CATransaction.withoutActions { probe?.frame = bounds }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        watch?.cancel()
        silence = SilenceWatch(limit: silence.limit)
        track(in: nil)
        let target = unsafe window == nil ? nil : probe
        watch = target.map { _ in
            track(in: layer)
            let ticks = AsyncTimerSequence(interval: silenceTimeout, clock: SuspendingClock())
            return Task { [weak self] in await ticks.prefix { _ in !Task.isCancelled }.forEach { _ in self?.restartIfSilent() } }
        }
    }

    private func restartIfSilent() {
        let isVisible = unsafe window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
        let restart = silence.needsRestart(after: reports.takeReadings(), isVisible: isVisible) ? self : nil
        restart?.track(in: nil)
        restart?.track(in: layer)
    }

    private func track(in layer: CALayer?) {
        switch probe {
        case nil: return
        case let probe?:
            CATransaction.withoutActions {
                switch layer {
                case nil:
                    reports.track(false)
                    probe.tracksLuma = false
                    probe.delegate = nil
                    probe.removeFromSuperlayer()
                case let layer?:
                    probe.frame = bounds
                    probe.delegate = reports
                    layer.insertSublayer(probe, at: 0)
                    reports.track(true)
                    probe.tracksLuma = true
                }
            }
            CATransaction.flush()
        }
    }
}

struct SilenceWatch: Equatable {
    let limit: Int
    private(set) var restarts = 0

    init(limit: Int = 5) { self.limit = limit }

    mutating func needsRestart(after readings: Int, isVisible: Bool) -> Bool {
        let needsRestart = readings == 0 && isVisible && restarts < limit
        restarts = readings > 0 ? 0 : restarts + (needsRestart ? 1 : 0)
        return needsRestart
    }
}

private final class LuminanceReports: NSObject, CABackdropLayerDelegate, Sendable {
    private let continuation: AsyncStream<Double>.Continuation
    private let readings = Mutex<Int?>(nil)

    init(_ continuation: AsyncStream<Double>.Continuation) { self.continuation = continuation }

    func backdropLayer(_: CABackdropLayer, didChangeLuma luminance: Double) {
        let active =
            luminance.isFinite
            && readings.withLock { count in
                count = count.map { $0 + 1 }
                return count != nil
            }
        (active ? continuation : nil)?.yield(luminance)
    }

    func track(_ enabled: Bool) { readings.withLock { $0 = enabled ? 0 : nil } }
    func takeReadings() -> Int { readings.withLock { count in exchange(&count, with: count.map { _ in 0 }) ?? 0 } }
    func finish() { continuation.finish() }
}
