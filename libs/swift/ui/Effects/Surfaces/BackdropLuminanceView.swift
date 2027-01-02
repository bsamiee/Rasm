public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import Interface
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
        let available = scale.isFinite && scale > 0 && (0...1).contains(opacity) && CACapability.backdropLuma.isAvailable
        let filter = available ? CAFilter.make(.colorMatrix, numbers: [:], mask: nil) : nil
        self.values = values
        let fallback = max(SuspendingClock().minimumResolution, interval * 4)
        let timeout = max(interval, silenceTimeout ?? fallback)
        self.silenceTimeout = timeout > .zero ? timeout : fallback
        silence = restartLimit.map(SilenceWatch.init(limit:)) ?? SilenceWatch()
        reports = LuminanceReports(continuation)
        probe = filter.flatMap { filter in
            let probe = CABackdropLayer()
            let isConfigured = probe.configureLuminance(
                enabled: true, windowServerAware: true, allowsFilteredLuma: true, scale: scale, groupName: UUID().uuidString, updateRate: max(.zero, interval) / .seconds(1), region: region)
            (probe.opacity, probe.filters) = (opacity, [filter])
            return isConfigured ? probe : nil
        }
        super.init(frame: .zero)
        switch probe {
        case .some: wantsLayer = true
        case nil: reports.finish()
        }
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
        watch = unsafe window.flatMap { _ in probe }.map { _ in
            track(in: layer)
            let ticks = AsyncTimerSequence(interval: silenceTimeout, clock: SuspendingClock())
            return Task { [weak self] in
                await ticks.prefix { _ in !Task.isCancelled }.filter { _ in await self?.needsRestart() == true }.forEach { _ in
                    self?.track(in: nil)
                    self?.track(in: self?.layer)
                }
            }
        }
    }

    private func needsRestart() -> Bool {
        let isVisible = unsafe window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor && !visibleRect.isEmpty
        return silence.needsRestart(after: reports.takeReadings(), isVisible: isVisible)
    }

    private func track(in layer: CALayer?) { probe?.report(to: reports, in: layer, over: bounds) }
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
        readings.withLock { count in
            let report = count.flatMap { value in luminance.isFinite ? value + 1 : nil }
            count = report ?? count
            return report.map { _ in continuation }
        }?.yield(luminance)
    }

    func track(_ enabled: Bool) { readings.withLock { $0 = enabled ? 0 : nil } }
    func takeReadings() -> Int { readings.withLock { count in exchange(&count, with: count.map { _ in 0 }) ?? 0 } }
    func finish() { continuation.finish() }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CABackdropLayer {
    fileprivate func report(to reports: LuminanceReports, in host: CALayer?, over bounds: CGRect) {
        CATransaction.withoutActions {
            switch host {
            case nil:
                reports.track(false)
                trackLuminance(false)
                delegate = nil
                removeFromSuperlayer()
            case let host?:
                (frame, delegate) = (bounds, reports)
                host.insertSublayer(self, at: 0)
                reports.track(true)
                trackLuminance(true)
            }
        }
        CATransaction.flush()
    }
}
