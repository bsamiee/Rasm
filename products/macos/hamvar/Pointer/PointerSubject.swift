internal import Foundation
internal import Host
internal import Pointer
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

nonisolated enum PointerSubject: CaseIterable, Identifiable, Sendable {
    case tracking
    case wheel
    case thumb
    case padTracking
    case padScroll
    case click

    struct Response: Sendable {
        let path: WritableKeyPath<PointerSettings, ResponseSettings> & Sendable
        var speed: WritableKeyPath<PointerSettings, Double?> { axis == .horizontal ? \.wheel.speed : path.appending(path: \.speed) }
        let filter: PointerFilter.Subject
        var axis = WheelEvent.Axis.vertical
        var quantity = ResponsePlot.Quantity.gain
        let unit: LocalizedStringResource
        let title: LocalizedStringResource
        let missing: LocalizedStringResource
    }

    static let devices: [Self] = [.tracking, .padTracking]

    var id: Self { self }
    var first: Self { spec.kind == .trackpad ? .padTracking : .tracking }
    var group: [Self] { Self.allCases.filter { subject in subject.spec.kind == spec.kind } }

    var spec: (title: LocalizedStringResource, heading: LocalizedStringResource, kind: DeviceModel.Category, response: Response?) {
        switch self {
        case .tracking:
            (
                "Tracking", "Mouse · Tracking", .mouse,
                Response(path: \.tracking, filter: .tracking, unit: "cm/s", title: "Screen distance over hand distance", missing: "Move the pointer to measure its speed.")
            )
        case .wheel:
            (
                "Scroll Wheel", "Mouse · Scroll Wheel", .mouse,
                Response(path: \.wheel, filter: .scrolling, quantity: .points, unit: "notches/s", title: "Points per step", missing: "Spin the scroll wheel to measure its speed.")
            )
        case .thumb:
            (
                "Thumb Wheel", "Mouse · Thumb Wheel", .mouse,
                Response(path: \.thumb, filter: .scrolling, axis: .horizontal, quantity: .points, unit: "steps/s", title: "Points per step", missing: "Spin the horizontal wheel to measure its speed.")
            )
        case .padTracking:
            (
                "Tracking", "Trackpad · Tracking", .trackpad,
                Response(path: \.padTracking, filter: .tracking, unit: "cm/s", title: "Screen distance over finger distance", missing: "Move the pointer to measure its speed.")
            )
        case .padScroll:
            (
                "Scroll", "Trackpad · Scroll", .trackpad,
                Response(path: \.padScroll, filter: .scrolling, unit: "cm/s", title: "Content distance over finger distance", missing: "Scroll with two fingers to measure speed.")
            )
        case .click: ("Click", "Trackpad · Click", .trackpad, nil)
        }
    }

    func fields(in settings: PointerSettings) -> [LocalizedStringResource] {
        func label<Value>(_ value: Value?, _ name: LocalizedStringResource) -> LocalizedStringResource? { value.map { _ in name } }
        let response = spec.response.map { response in settings[keyPath: response.path] } ?? ResponseSettings()
        let (hardware, trackpad) = (settings.hardware, settings.trackpad)
        let shared = [
            label(response.path, "Curve"), label(response.speed, "Speed"), label(response.isAccelerated, "Acceleration"), label(response.buttonMode, "Button mode"),
            label(response.curve, "Custom curve"), label(response.parameters, "Custom curve"), label(response.usesFineSteps, "Fine steps"), label(response.easing, "Easing"),
            label(response.direction, "Direction")
        ]
        let own =
            switch self {
            case .tracking: [label(hardware.dpi, "Sensor"), label(settings.axes, "Axes"), label(settings.conversion, "Motion to scroll"), label(hardware.reportInterval, "Report rate")]
            case .wheel:
                [
                    label(response.duration, "Duration"), label(hardware.release, "Release"), label(hardware.ratchet, "Wheel mode"), label(hardware.torque, "Torque"),
                    label(settings.wheelTransform, "Scroll axes")
                ]
            case .thumb: [label(response.duration, "Duration")]
            case .padTracking: [label(trackpad.isIgnoredWithMouse, "With a mouse"), label(settings.axes, "Axes"), label(settings.conversion, "Motion to scroll")]
            case .padScroll: [label(trackpad.usesMomentumScroll, "Inertia"), label(response.duration, "Glide"), label(settings.wheelTransform, "Scroll axes")]
            case .click:
                [
                    label(trackpad.click, "Click"), label(trackpad.secondClick, "Force Click threshold"), label(trackpad.usesForceClick, "Force Click"),
                    label(trackpad.actuatesDetents, "Haptic detents"), label(trackpad.usesTapToClick, "Tap to click"), label(trackpad.dragging, "Dragging"),
                    label(trackpad.usesSilentClick, "Quiet Click")
                ]
            }
        return (shared + own).compactMap(\.self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PointerSettings {
    nonisolated var titles: [String] {
        PointerSubject.allCases.flatMap { subject in subject.fields(in: self).map { field in String(localized: "\(String(localized: subject.spec.heading)) · \(String(localized: field))") } }
    }
}
