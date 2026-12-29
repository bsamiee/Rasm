public import AppKit
internal import AsyncAlgorithms
internal import Concurrency
internal import MacOSSPI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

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
    private let readings = Mutex(0)

    init(_ continuation: AsyncStream<Double>.Continuation) { self.continuation = continuation }

    func backdropLayer(_: CABackdropLayer, didChangeLuma luminance: Double) {
        switch luminance.isFinite {
        case true:
            readings.withLock { count in count += 1 }
            continuation.yield(luminance)
        case false: ()
        }
    }

    func takeReadings() -> Int { readings.withLock { count in exchange(&count, with: 0) } }

    func finish() { continuation.finish() }
}

public final class BackdropLuminanceView: NSView {
    public let values: AsyncStream<Double>
    private let silenceTimeout: Duration
    private let reports: LuminanceReports
    private let probe: CABackdropLayer?
    private var silence: SilenceWatch
    private var watch: Task<Void, Never>?

    public init(interval: Duration = .milliseconds(250), region: CGRect = .zero, restartLimit: Int? = nil, silenceTimeout: Duration? = nil) {
        let (values, continuation) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let isAvailable = OverlaySurface.capabilities.contains(.backdropLuminance)
        self.values = values
        self.silenceTimeout = max(interval, silenceTimeout ?? max(.milliseconds(500), interval * 4))
        silence = restartLimit.map(SilenceWatch.init(limit:)) ?? SilenceWatch()
        (reports, probe) = (LuminanceReports(continuation), isAvailable ? CABackdropLayer() : nil)
        super.init(frame: .zero)
        wantsLayer = true
        switch probe {
        case let probe?:
            (probe.enabled, probe.windowServerAware, probe.allowsFilteredLuma) = (true, true, true)
            (probe.scale, probe.groupName, probe.opacity) = (0.5, UUID().uuidString, 0.01)
            (probe.lumaUpdateRate, probe.lumaSubrect) = (interval / .seconds(1), region)
            probe.filters = [CAFilter(type: ca_filter_color_matrix())].compactMap(\.self)
            probe.delegate = reports
        case nil: reports.finish()
        }
    }

    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        watch?.cancel()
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
        withdraw()
        watch = unsafe window == nil || probe == nil ? nil : follow()
    }

    private func follow() -> Task<Void, Never> {
        insert()
        let ticks = AsyncTimerSequence(interval: silenceTimeout, clock: .continuous)
        return Task { [weak self] in await ticks.forEach { _ in self?.restartIfSilent() } }
    }

    private func restartIfSilent() {
        let isVisible = unsafe window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
        switch silence.needsRestart(after: reports.takeReadings(), isVisible: isVisible) {
        case true:
            withdraw()
            insert()
        case false: ()
        }
    }

    private func insert() {
        CATransaction.withoutActions {
            switch probe {
            case let probe?:
                probe.frame = bounds
                layer?.insertSublayer(probe, at: 0)
                probe.tracksLuma = true
            case nil: ()
            }
        }
        CATransaction.flush()
    }

    private func withdraw() {
        CATransaction.withoutActions {
            probe?.tracksLuma = false
            probe?.removeFromSuperlayer()
        }
        CATransaction.flush()
    }
}
