internal import CoreGraphics
internal import Desktop
internal import Encoding
internal import Foundation
internal import HIDDevices
private import OrderedCollections
internal import Pointer
internal import Tagged
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

extension Motion {
    nonisolated struct Reading: Identifiable, Sendable {
        let id: Device.ID
        let isTrackpad: Bool
        var supportsThreeFingerDrag = false
        var observed = PointerSettings()
        var system: [PointerFilter.Subject: PointerFilter.Snapshot] = [:]
        var effective: [PointerFilter.Subject: PointerFilter.Snapshot] = [:]
        var calibration: PointerCalibration?
        var sensor: HIDPP.Sensor?
        var wheel: HIDPP.Wheel?
        var thumb: HIDPP.Thumbwheel?
        var shift: HIDPP.SmartShift?
        var measured: WheelSubdivision?
        var motion = SpeedDistribution([])
        var wheelRates = SpeedDistribution([])
        var thumbRates = SpeedDistribution([])
        var pressures = SpeedDistribution([])
        var clickForces: [TrackpadSettings.Click: Double] = [:]
        var thresholds: [TrackpadSettings.Click: SIMD2<Double>] = [:]
        private var failures: OrderedSet<String> = []
        var failure: String? { failures.isEmpty ? nil : failures.joined(separator: "\n") }
        var isHeld = false
        var heldBy: String?

        init(id: Device.ID, isTrackpad: Bool) { (self.id, self.isTrackpad) = (id, isTrackpad) }

        mutating func record(_ error: any Error) { _ = failures.append(error.localizedDescription) }

        var tracking: PointerFilter.Snapshot? { effective[.tracking] ?? system[.tracking] }
        var scrolling: PointerFilter.Snapshot? { effective[.scrolling] ?? system[.scrolling] }
        var systemGlide: Duration? { observed.glide }
        var fineStepsPerNotch: Double? { measured.map { Double($0.countsPerTurn) / Double($0.nativePerTurn) } }
        var resolutions: [Int] { sensor?.resolutions.map(Int.init) ?? [] }
        var defaultDPI: Int? { sensor?.defaultDPI.map(Int.init) }
        var releases: [UInt8] { shift?.active == nil ? [] : Array(1...50) + [.max] }
        var trackingStops: [Double] { PointerFilter.Subject.tracking.systemStops(for: isTrackpad ? .trackpad : .mouse) }
        var scrollingStops: [Double] { PointerFilter.Subject.scrolling.systemStops(for: isTrackpad ? .trackpad : .mouse) }

        func pointer(at index: Double, accelerated: Bool = true) throws(PointerError) -> PointerTransfer? { try system[.tracking]?.pointerTransfer(systemIndex: index, accelerated: accelerated) }

        func scroll(at index: Double, along axis: PointerFilter.Snapshot.Axis = .vertical) throws(PointerError) -> WheelTransfer? {
            try system[.scrolling]?.wheelTransfer(along: axis, systemIndex: index)
        }
    }

    nonisolated static let pointsPerLine = CGEventSource(stateID: .combinedSessionState)?.pixelsPerLine ?? 10
    nonisolated static let minimumLines = 1 / pointsPerLine
}

// --- [OPERATIONS] ----------------------------------------------------------------------

nonisolated extension Motion.Reading {
    static func trackingLimits(trackpad: Bool) -> CurveCalibration.Limits {
        trackpad ? .init(low: 0.25...4, ratio: 1...16, knee: 1...64) : .init(low: 0.5...32, ratio: 1...8, knee: 0.5...64, rollOff: 1...64, rollOffSeparation: 1.02)
    }

    static func wheelLimits(thumb: Bool) -> CurveCalibration.Limits {
        .init(low: Motion.pointsPerLine...(thumb ? 10_000 : 4_000), ratio: 1...16, knee: 1...400, rollOff: 8...400, rollOffSeparation: 1.02)
    }

    func trackingCalibration(dpi: Int? = nil) throws(PointerError) -> CurveCalibration? {
        switch (calibration, try system[.tracking]?.pointerTransfer()) {
        case (let base?, let transfer?):
            let physical =
                try dpi.map { dpi throws(PointerError) in try PointerCalibration(dpi: dpi, reportRate: base.reportRate, pointsPerMillimeter: base.pointsPerMillimeter, backingScale: base.backingScale)
                } ?? base
            return try CurveCalibration(tracking: physical, through: transfer, limits: Self.trackingLimits(trackpad: isTrackpad))
        default: return nil
        }
    }

    func scrollCalibration() throws(PointerError) -> CurveCalibration? {
        switch (isTrackpad, calibration, try system[.scrolling]?.wheelTransfer(along: .vertical)) {
        case (true, let sensor?, let transfer?): try CurveCalibration(scroll: sensor, through: transfer, pointsPerLine: Motion.pointsPerLine, limits: Self.trackingLimits(trackpad: true))
        case (false, _, let transfer?): try CurveCalibration(wheel: transfer, pointsPerLine: Motion.pointsPerLine, limits: Self.wheelLimits(thumb: false))
        default: nil
        }
    }

    func thumbCalibration(fine: Bool) throws(PointerError) -> CurveCalibration? {
        try thumbReference(fine: fine).map { reference throws(PointerError) in try CurveCalibration(thumbReference: reference, limits: Self.wheelLimits(thumb: true)) }
    }

    func subdivision(thumb: Bool, fine: Bool) throws(PointerError) -> WheelSubdivision? {
        let mode: WheelSubdivision.Delivery = fine ? .eachCount : .wholeSteps
        switch (thumb, self.thumb, wheel) {
        case (true, let sensor?, _): return try WheelSubdivision(nativePerTurn: Int(sensor.nativeCountsPerTurn), countsPerTurn: Int(sensor.divertedCountsPerTurn), delivery: mode)
        case (false, _, let sensor?):
            let notches = max(1, Int(sensor.ratchetsPerTurn ?? 0))
            let counts = fine ? Int(sensor.multiplier) : 1
            return try fine && measured != nil ? measured : WheelSubdivision(nativePerTurn: notches, countsPerTurn: notches * counts, delivery: mode)
        default: return nil
        }
    }

    func thumbReference(fine: Bool) throws(PointerError) -> Double? {
        try subdivision(thumb: true, fine: fine).map { steps in
            let cliff = Duration.seconds(1) / WheelTransfer.gapLimit
            return max(0.6, cliff * steps.stepsPerIncrement / 2)
        }
    }

    func response(_ request: CurveCalibration.Request?, using calibration: CurveCalibration?) throws(PointerError) -> ParametricCurve {
        let proposal = try PointerError.require(request, or: .missingInterval)
        return try PointerError.require(calibration, or: .unsupportedDomain).projecting(.low(proposal.low), from: proposal).encoded()
    }

    // --- [MEASUREMENT]

    mutating func updateCalibration(for display: Display?, reportRate: Double?) throws(PointerError) {
        let transfer = try isTrackpad ? system[.tracking]?.pointerTransfer() : nil
        let resolution = sensor.map { Double($0.current) } ?? transfer?.resolution
        calibration = try resolution.map { dpi throws(PointerError) in
            try PointerCalibration(dpi: dpi, reportRate: reportRate ?? transfer?.reportRate, pointsPerMillimeter: display?.configuration.pointsPerMillimeter, backingScale: display?.effectiveScale)
        }
    }

    mutating func adopt(_ pad: TrackpadSettings?) throws(PointerError) {
        let speed = system[.tracking]?.index
        let scrollingSpeed = system[.scrolling]?.index
        let threshold: UInt8? =
            switch shift?.active {
            case .quarterTurnsPerSecond(let threshold): threshold
            case .never: .max
            case nil: nil
            }
        observed =
            isTrackpad
            ? PointerSettings(
                padTracking: .system, padSpeed: speed, withMouse: pad?.ignoreWithMouse.map(!), padScroll: .system, padScrollingSpeed: scrollingSpeed, inertia: pad?.inertia, click: pad?.click,
                forceClick: pad?.forceClick, tapToClick: pad?.tapToClick, dragging: pad?.dragging, quietClick: pad?.quietClick)
            : PointerSettings(
                tracking: .system, speed: speed, acceleration: tracking.map { !$0.isLinear }, dpi: sensor.map { Int($0.current) }, wheel: .system, scrollingSpeed: scrollingSpeed,
                fineSteps: wheel?.highResolution, release: threshold, thumb: .system)
        func curve(_ snapshot: PointerFilter.Snapshot?) throws(PointerError) -> ParametricCurve? {
            switch (snapshot, snapshot?.index) {
            case (let snapshot?, let index?) where isTrackpad:
                switch try snapshot.diagnostic(along: .vertical)?.parameters {
                case let value?: return value
                case nil: return try snapshot.driverCurves.map { rows throws(PointerError) in try ParametricCurve(interpolating: rows, at: index) }
                }
            default: return nil
            }
        }
        observed.padTrackingCurve = try curve(tracking)
        observed.padScrollCurve = try curve(scrolling)
    }

    mutating func seedCurves() throws(PointerError) {
        func request(_ low: Double?, from rates: SpeedDistribution) -> CurveCalibration.Request? {
            low.flatMap { low in rates.quantile(0.9).map { knee in .init(low: low, ratio: 1, knee: knee, rise: .quartic, rollOff: nil) } }
        }
        func wheelSeed(_ axis: PointerFilter.Snapshot.Axis, rates: SpeedDistribution) throws(PointerError) -> CurveCalibration.Request? {
            switch (rates.quantile(0.5), system[.scrolling]) {
            case (let rate?, let snapshot?) where !isTrackpad:
                let distance = try snapshot.wheelTransfer(along: axis)?.reading(at: rate).steady.fields(pointsPerLine: Motion.pointsPerLine, minimumLines: Motion.minimumLines).travel
                return request(distance, from: rates)
            default: return nil
            }
        }
        switch (observed.trackingCurve, observed.speed, motion.maximum) {
        case (nil, let speed?, .some):
            let linear = try pointer(at: speed, accelerated: false)
            let points = try linear?.displacement(for: SIMD2(1, 0), elapsed: nil).x
            observed.trackingCurve = request(points.flatMap { calibration?.gain(pointsPerCount: $0) }, from: motion)
        default: ()
        }
        switch observed.wheelCurve {
        case nil: observed.wheelCurve = try wheelSeed(.vertical, rates: wheelRates)
        case .some: break
        }
        switch observed.thumbCurve {
        case nil: observed.thumbCurve = try wheelSeed(.horizontal, rates: thumbRates)
        case .some: break
        }
    }
}
