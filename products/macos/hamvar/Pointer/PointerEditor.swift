internal import Color
internal import Containers
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import Pointer
internal import SwiftUI
internal import Tagged
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

struct PointerNotice {
    let title: LocalizedStringResource
    let fraction: Double
}

struct PointerField<Value: Equatable> {
    let edit: EditSession<Value>
    let hint: String
    let isDimmed: Bool
    let isOverride: Bool
    let notify: @MainActor (PointerNotice?) -> Void

    func projecting<Part: Equatable>(
        _ read: @escaping (Value) throws(PointerError) -> Part, report: @escaping (PointerError) -> Void, restoring: ((Value, Value) throws(PointerError) -> Value)? = nil,
        write: @escaping (Part, Value) throws(PointerError) -> Value
    ) throws(PointerError) -> PointerField<Part> { over(try edit.map(read, write, restoring: restoring, onRefusal: report)) }

    func over<Part>(_ edit: EditSession<Part>) -> PointerField<Part> { PointerField<Part>(edit: edit, hint: hint, isDimmed: isDimmed, isOverride: isOverride, notify: notify) }

    func indicate(from previous: Value?, _ notice: (Value) -> PointerNotice) { notify(previous == nil || previous == edit.value ? nil : notice(edit.value)) }
}

struct PointerEditor {
    let subject: PointerSubject
    let reading: Motion.Reading?
    let profiles: EditSession<ScopedSettings<Profile, Device.ID, String>>
    let scope: ScopedSettings<Profile, Device.ID, String>.Scope
    let application: String?
    let applicationNames: [String: String]
    let explicitOnly: Bool
    let cache: ResponsePlot.Cache
    let resolution: Int
    let denseTickLimit: Int
    let indicate: @MainActor (PointerNotice?) -> Void
    let report: (PointerError) -> Void

    // --- [SCOPES]

    private func destination<Value>(_ path: KeyPath<PointerSettings, Value?>) -> ScopedSettings<Profile, Device.ID, String>.Scope {
        application.flatMap { app in profiles.value.settings(in: .application(app))[keyPath: path].map { _ in .application(app) } } ?? scope
    }

    private func linked<A, B>(_ first: KeyPath<PointerSettings, A?>, _ second: KeyPath<PointerSettings, B?>) -> ScopedSettings<Profile, Device.ID, String>.Scope {
        let layer = destination(first)
        return layer == scope ? destination(second) : layer
    }

    private func resolved<Value>(
        _ key: KeyPath<PointerSettings, Value?>, in profiles: ScopedSettings<Profile, Device.ID, String>, scope: ScopedSettings<Profile, Device.ID, String>.Scope, observed: Bool = true
    ) -> (value: Value, source: ScopedSettings<Profile, Device.ID, String>.Scope)? { profiles.resolve(key, in: scope, for: reading?.id, observed: observed ? reading?.observed ?? .init() : .init()) }

    private func origin(of source: ScopedSettings<Profile, Device.ID, String>.Scope?, isInherited: Bool) -> String? {
        switch source {
        case .application(let bundle)?: ApplicationLabel.title(applicationNames[bundle])
        case .profile(let id)? where isInherited: profiles.value[id]?.name
        case .shared? where isInherited: String(localized: "Shared values")
        case .device? where isInherited: String(localized: "Device settings")
        case .profile, .shared, .device, nil: nil
        }
    }

    // --- [VALUES]

    func value<Value>(_ key: KeyPath<PointerSettings, Value?>, observed: Bool = true) -> Value? { resolved(key, in: profiles.value, scope: destination(key), observed: observed)?.value }

    func field<Value: Equatable>(
        _ key: WritableKeyPath<PointerSettings, Value?>, in layer: ScopedSettings<Profile, Device.ID, String>.Scope? = nil, fallback: Value? = nil, observed: Bool = true, defaultValue: Value? = nil,
        linked: @escaping (inout ScopedSettings<Profile, Device.ID, String>, Value?) -> Void = { _, _ in }
    ) -> PointerField<Value>? {
        let scope = layer ?? destination(key)
        func resolve(_ profiles: ScopedSettings<Profile, Device.ID, String>) -> (value: Value, source: ScopedSettings<Profile, Device.ID, String>.Scope)? {
            resolved(key, in: profiles, scope: scope, observed: observed)
        }
        func applying(_ value: Value?, to profiles: ScopedSettings<Profile, Device.ID, String>) -> ScopedSettings<Profile, Device.ID, String> {
            var next = profiles
            next.set(value, for: key, in: scope)
            linked(&next, resolve(next)?.value)
            return next
        }
        let current = resolve(profiles.value)
        let isInherited = current?.source != scope && scope != .shared
        let initial = explicitOnly && current?.source != scope ? nil : current?.value ?? fallback
        return initial.map { initial in
            let held = reading?.wasReplaced == true && current?.source == scope ? String(localized: "An external change was restored") : nil
            let hint = [origin(of: current?.source, isInherited: isInherited), held].compactMap(\.self).joined(separator: "\n")
            let own = profiles.map({ profiles in profiles.settings(in: scope)[keyPath: key] }, applying).inheriting(resolve(applying(nil, to: profiles.value))?.value ?? fallback ?? initial)
            let replacement = scope == .shared && !explicitOnly ? defaultValue : nil
            return PointerField(
                edit: replacement.map { baseline in own.resetting(to: baseline) } ?? own, hint: hint, isDimmed: isInherited || held != nil,
                isOverride: !isInherited && application.map { app in scope == .application(app) } == true, notify: indicate)
        }
    }

    // --- [RESPONSE]

    func responseValue<Value>(_ member: KeyPath<ResponseSettings, Value?>, observed: Bool = true) -> Value? {
        subject.spec.response.flatMap { response in value(response.path.appending(path: member), observed: observed) }
    }

    func responseField<Value: Equatable>(_ member: WritableKeyPath<ResponseSettings, Value?>, fallback: Value? = nil, observed: Bool = true) -> PointerField<Value>? {
        subject.spec.response.flatMap { response in field(response.path.appending(path: member), fallback: fallback, observed: observed) }
    }

    private var wheel: ResponseSettings { ResponseSettings(path: value(\.wheel.path), usesFineSteps: value(\.wheel.usesFineSteps, observed: false), duration: value(\.wheel.duration)) }

    var usesCustom: Bool { explicitOnly ? responseField(\.curve) != nil || responseField(\.parameters) != nil : responseValue(\.path) == .custom }
    var usesFineSteps: Bool { usesCustom && responseValue(\.usesFineSteps, observed: false) == true }
    var isPosted: Bool { subject == .thumb || wheel.requiresPosting }
    var sharesWheel: Bool { subject == .thumb && !usesCustom && wheel.path == .custom && !wheel.requiresPosting }

    // --- [TRACKPAD]

    var tapping: PointerField<Bool>? {
        let layer = linked(\.trackpad.usesTapToClick, \.trackpad.dragging)
        return field(\.trackpad.usesTapToClick, in: layer) { next, isEnabled in
            let needsTap = resolved(\.trackpad.dragging, in: next, scope: layer)?.value.requiresTap == true
            next.set(isEnabled == false && needsTap ? .off : next.settings(in: layer).trackpad.dragging, for: \.trackpad.dragging, in: layer)
        }
    }

    var dragging: PointerField<TrackpadSettings.Dragging>? {
        let layer = linked(\.trackpad.usesTapToClick, \.trackpad.dragging)
        return field(\.trackpad.dragging, in: layer) { next, gesture in
            let isTapping = resolved(\.trackpad.usesTapToClick, in: next, scope: layer)?.value == true
            next.set(gesture?.requiresTap == true && !isTapping ? true : next.settings(in: layer).trackpad.usesTapToClick, for: \.trackpad.usesTapToClick, in: layer)
        }
    }

    // --- [SENSOR]

    func match(dpi: Int, pointsPerCount: Double, scale: NumericScale) {
        let layer = linked(\.hardware.dpi, \.tracking.speed)
        let before = profiles.value
        var next = before
        next.set(Double(dpi), for: \.hardware.dpi, in: layer)
        next.set(pointsPerCount, for: \.tracking.speed, in: layer)
        profiles.set(next)
        indicate(profiles.value == before ? nil : PointerNotice(title: "Sensor · \(dpi) dpi", fraction: scale.fraction(of: Double(dpi))))
    }
}

struct PointerBar: Identifiable {
    nonisolated enum Parameter: Hashable, Sendable {
        case speed
        case systemSpeed
        case distance
        case acceleration
        case knee
        case rollOff
        case sensor
        case release
        case duration
        case easing
        case inertia

        var title: LocalizedStringResource { description().title }

        func description(for subject: PointerSubject? = nil) -> (title: LocalizedStringResource, detail: LocalizedStringResource) {
            switch (self, subject) {
            case (.speed, .wheel), (.speed, .thumb): ("Speed", "How far one step moves the page at your usual turning speed.")
            case (.speed, _): ("Speed", "Drag the speed point vertically to change how far movement travels on screen.")
            case (.systemSpeed, _): ("System speed", "System setting before calibration. Move or scroll to measure its effect.")
            case (.distance, _): ("Distance", "How far one step moves the page when you turn the wheel slowly.")
            case (.acceleration, .padTracking), (.acceleration, .padScroll): ("Acceleration", "Gain at your usual finger speed compared with the slowest movement.")
            case (.acceleration, _): ("Acceleration", "How much the response grows between slow movement and the knee.")
            case (.knee, _): ("Knee", "The speed where the response starts to level out.")
            case (.rollOff, _): ("Roll-off", "Above this speed the response starts to fall.")
            case (.sensor, _): ("Sensor", "Counts per inch. Drag the reading floor to change the sensor resolution.")
            case (.release, _): ("Release", "How fast you need to turn the wheel before it spins freely.")
            case (.duration, _): ("Duration", "Time to finish scrolling one step. Off delivers the entire step at once.")
            case (.easing, _): ("Easing", "How much of a step arrives in the first half of its duration.")
            case (.inertia, _): ("Inertia", "The time constant controls how quickly scrolling slows after you lift your fingers.")
            }
        }
    }

    nonisolated enum Unit: Sendable {
        case multiplier
        case suffix(LocalizedStringResource)

        var label: Text {
            switch self {
            case .multiplier: Text("×")
            case .suffix(let unit): Text(unit)
            }
        }
    }

    let id: Parameter
    let field: PointerField<Double>
    let scale: NumericScale
    var unit: Unit?
    var digits = 1
    var ticks = false
    var minimum: LocalizedStringResource?
    var maximum: LocalizedStringResource?
    var reach: NumericScale.Reach?
    var recommendation: (value: Double, reason: LocalizedStringResource, apply: (() -> Void)?)?

    var initial: Double { field.edit.origin ?? field.edit.value }

    var suggested: Double? {
        recommendation.flatMap { suggestion in
            let precision = pow(10.0, Double(digits))
            let isUnchanged = (initial * precision).rounded() == (suggestion.value * precision).rounded()
            return scale.range.contains(suggestion.value) && (!isUnchanged || suggestion.apply != nil) ? suggestion.value : nil
        }
    }

    var reason: Text { recommendation.map { suggestion in Text(suggestion.reason) } ?? Text(id.title) }
    var format: FloatingPointFormatStyle<Double> { .number.precision(.fractionLength(0...digits)) }
    var axis: AdjustableAxis { AdjustableAxis(id.title, on: reach.map { reach in scale.attracting(within: reach) } ?? scale, format: format, unit: unit?.label) }

    // --- [CHANGES]

    func indicateChange(from previous: Double) { field.indicate(from: previous) { value in PointerNotice(title: id.title, fraction: scale.fraction(of: value)) } }

    private func change(_ work: () -> Void) {
        let previous = field.edit.value
        work()
        indicateChange(from: previous)
    }

    func reset() { change(field.edit.reset) }

    func recommend() {
        let apply = recommendation.map { suggestion in suggestion.apply ?? { change { field.edit.set(suggestion.value) } } }
        apply?()
    }

    // --- [CONTROLS]

    private func label(_ value: Double) -> Text {
        let number = Text(value, format: format)
        return switch (minimum, maximum, unit) {
        case (let label?, _, _) where value == scale.range.lowerBound: Text(label)
        case (_, let label?, _) where value == scale.range.upperBound: Text(label)
        case (_, _, .multiplier): Text("×\(number)")
        case (_, _, .suffix(let suffix)): Text("\(number) \(Text(suffix))")
        case (_, _, nil): number
        }
    }

    func slider(focus: FocusState<Parameter?>.Binding, active: Binding<Parameter?>) -> some View {
        ValueSlider(
            id.title, selection: .value(field.edit.editing(active, as: id)), scale: scale, format: format, unit: unit?.label, display: label, reset: (Text("Reset"), reset),
            recommendation: suggested.map { value in (value, Text("Use recommendation"), reason, recommend) }, minimumValueLabel: { label(scale.range.lowerBound) },
            maximumValueLabel: { label(scale.range.upperBound) }
        ).numericEntry(focus, equals: id)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    func pointerRow<Value>(_ field: PointerField<Value>, slider: Bool = false, reset: (() -> Void)? = nil, detail: LocalizedStringResource? = nil) -> some View {
        let source = Text(verbatim: field.hint)
        let hint = detail.map { detail in field.hint.isEmpty ? Text(detail) : Text("\(source)\n\(Text(detail))") } ?? source
        return modifier(Theme.panel.menu.row).inheritedValue(field.isDimmed, showsIndicator: field.isOverride, resetTitle: Text("Reset"), reset: slider ? nil : reset ?? field.edit.reset).help(hint)
            .accessibilityHint(hint, isEnabled: detail != nil || !field.hint.isEmpty)
    }
}
