internal import Foundation
internal import Pointer
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated struct PointerSettings: Codable, Equatable, Sendable {
    enum Path: String, Codable, CaseIterable, Sendable {
        case system
        case custom
    }

    enum Direction: String, Codable, CaseIterable, Sendable {
        case natural
        case reversed

        var rewrite: WheelEvent.Direction { self == .natural ? .natural : .reversed }
    }

    struct Axes: Codable, Equatable, Sendable {
        var scale: SIMD2<Double>
        var swap: Bool
    }

    var tracking: Path?
    var speed: Double?
    var acceleration: Bool?
    var dpi: Int?
    var trackingCurve: CurveCalibration.Request?
    var axes: Axes?
    var wheel: Path?
    var scrollingSpeed: Double?
    var wheelDirection: Direction?
    var wheelCurve: CurveCalibration.Request?
    var fineSteps: Bool?
    var wheelDuration: Duration?
    var wheelEasing: Double?
    var release: UInt8?
    var thumb: Path?
    var thumbDirection: Direction?
    var thumbCurve: CurveCalibration.Request?
    var thumbFineSteps: Bool?
    var thumbDuration: Duration?
    var thumbEasing: Double?
    var padTracking: Path?
    var padSpeed: Double?
    var padTrackingCurve: ParametricCurve?
    var withMouse: Bool?
    var padScroll: Path?
    var padScrollingSpeed: Double?
    var padScrollCurve: ParametricCurve?
    var padDirection: Direction?
    var inertia: Bool?
    var glide: Duration?
    var click: TrackpadSettings.Click?
    var forceClick: Bool?
    var tapToClick: Bool?
    var dragging: TrackpadSettings.Dragging?
    var quietClick: Bool?
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerSettings {
    static func overrides(in profiles: Profiles, for device: Device.ID, application: String?, trackpad: Bool) -> Self {
        func value<Value>(_ field: KeyPath<Self, Value?>) -> Value? { profiles.resolve(field, for: device, application: application)?.value }

        return trackpad
            ? Self(
                padTracking: value(\.padTracking), padSpeed: value(\.padSpeed), padTrackingCurve: value(\.padTrackingCurve), withMouse: value(\.withMouse), padScroll: value(\.padScroll),
                padScrollingSpeed: value(\.padScrollingSpeed), padScrollCurve: value(\.padScrollCurve), padDirection: value(\.padDirection), inertia: value(\.inertia), glide: value(\.glide),
                click: value(\.click), forceClick: value(\.forceClick), tapToClick: value(\.tapToClick), dragging: value(\.dragging), quietClick: value(\.quietClick))
            : Self(
                tracking: value(\.tracking), speed: value(\.speed), acceleration: value(\.acceleration), dpi: value(\.dpi), trackingCurve: value(\.trackingCurve), axes: value(\.axes),
                wheel: value(\.wheel), scrollingSpeed: value(\.scrollingSpeed), wheelDirection: value(\.wheelDirection), wheelCurve: value(\.wheelCurve), fineSteps: value(\.fineSteps),
                wheelDuration: value(\.wheelDuration), wheelEasing: value(\.wheelEasing), release: value(\.release), thumb: value(\.thumb), thumbDirection: value(\.thumbDirection),
                thumbCurve: value(\.thumbCurve), thumbFineSteps: value(\.thumbFineSteps), thumbDuration: value(\.thumbDuration), thumbEasing: value(\.thumbEasing))
    }

    nonisolated var postsWheel: Bool { wheel == .custom && (fineSteps == true || (wheelDuration ?? .zero) > .zero) }
}
