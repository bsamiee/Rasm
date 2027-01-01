internal import Color
internal import Foundation
internal import IdentifiedCollections
internal import Interface
internal import Pointer
internal import SwiftUI
internal import Tagged
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

struct PointerField<Value: Equatable> {
    let edit: EditSession<Value>
    let baseline: () -> Value?
    let hint: String
    let isDimmed: Bool
    let isOverride: Bool
    let indicate: (@MainActor (LocalizedStringResource, Double) -> Void)?
    let reset: () -> Void

    var binding: Binding<Value> { edit.binding }

    func map<Part: Equatable>(_ read: @escaping (Value) -> Part, _ write: @escaping (Part, Value) -> Value, restoring: ((Value, Value) -> Value)? = nil) -> PointerField<Part> {
        PointerField<Part>(
            edit: edit.map(read, write), baseline: { baseline().map(read) }, hint: hint, isDimmed: isDimmed, isOverride: isOverride, indicate: indicate,
            reset: {
                switch restoring.flatMap({ restore in baseline().map { ($0, restore($0, edit.value)) } }) {
                case (let original, let next)?: next == original ? reset() : edit.set(next)
                case nil: reset()
                }
            })
    }
}

struct PointerEditor {
    let subject: PointerSubject
    let reading: Motion.Reading?
    let profiles: EditSession<Profiles>
    let scope: Profiles.Scope
    let application: String?
    let explicitOnly: Bool
    let cache: ResponsePlot.Cache
    let resolution: Int
    let indicate: (@MainActor (LocalizedStringResource, Double) -> Void)?
    let report: (PointerError) -> Void

    private func destination<Value>(_ path: KeyPath<PointerSettings, Value?>) -> Profiles.Scope {
        switch application {
        case let app? where profiles.value.settings(in: .application(app))[keyPath: path] != nil: .application(app)
        default: scope
        }
    }

    private func linked<A, B>(_ first: KeyPath<PointerSettings, A?>, _ second: KeyPath<PointerSettings, B?>) -> Profiles.Scope {
        let layer = destination(first)
        return layer == scope ? destination(second) : layer
    }

    private func resolved<Value>(_ key: KeyPath<PointerSettings, Value?>, in profiles: Profiles, scope: Profiles.Scope, observed: Bool = true) -> (value: Value, source: Profiles.Scope)? {
        profiles.resolve(key, in: scope, for: reading?.id, observed: observed ? reading?.observed ?? .init() : .init())
    }

    func value<Value>(_ key: KeyPath<PointerSettings, Value?>, observed: Bool = true) -> Value? { resolved(key, in: profiles.value, scope: destination(key), observed: observed)?.value }

    func field<Value: Equatable>(
        _ key: WritableKeyPath<PointerSettings, Value?>, in layer: Profiles.Scope? = nil, fallback: Value? = nil, observed: Bool = true, defaultValue: Value? = nil,
        linked: ((inout Profiles, Value?) -> Void)? = nil
    ) -> PointerField<Value>? {
        let scope = layer ?? destination(key)
        let replacement = scope == .shared && !explicitOnly ? defaultValue : nil
        func resolve(_ profiles: Profiles) -> (value: Value, source: Profiles.Scope)? { resolved(key, in: profiles, scope: scope, observed: observed) }
        func applying(_ value: Value?, to profiles: Profiles) -> Profiles {
            var next = profiles
            next.set(value, for: key, in: scope)
            switch linked {
            case let linked?:
                let accepted = resolve(next)?.value
                linked(&next, accepted)
            case nil: break
            }
            return next
        }
        let current = resolve(profiles.value)
        let inherited = current?.source != scope && scope != .shared
        let initial = explicitOnly && current?.source != scope ? nil : current?.value ?? fallback
        return initial.map { initial in
            let source: String? =
                switch current?.source {
                case .application(let bundle)?: bundle
                case .profile(let id)? where inherited: profiles.value.named[id: id]?.name
                case .shared? where inherited: String(localized: "Shared values")
                case .device? where inherited: String(localized: "Device settings")
                default: nil
                }
            let held: String? =
                switch reading {
                case let unit? where unit.isHeld && current?.source == scope:
                    unit.heldBy.map { String(localized: "Changed by \($0) and restored") } ?? String(localized: "An external change was restored")
                default: nil
                }
            let hint = [source, held].compactMap(\.self).joined(separator: "\n")
            return PointerField(
                edit: profiles.map({ resolve($0)?.value ?? fallback ?? initial }, applying), baseline: { resolve(applying(nil, to: profiles.value))?.value ?? fallback }, hint: hint,
                isDimmed: inherited || held != nil, isOverride: !inherited && application.map(Profiles.Scope.application) == scope, indicate: indicate,
                reset: { profiles.set(applying(replacement, to: profiles.value)) })
        }
    }

    var tapping: PointerField<Bool>? {
        let layer = linked(\.tapToClick, \.dragging)
        return field(\.tapToClick, in: layer) { next, enabled in
            switch resolved(\.dragging, in: next, scope: layer)?.value {
            case let mode? where enabled == false && mode.requiresTap: next.set(.hold, for: \.dragging, in: layer)
            default: break
            }
        }
    }

    var dragging: PointerField<TrackpadSettings.Dragging>? {
        let layer = linked(\.tapToClick, \.dragging)
        return field(\.dragging, in: layer) { next, gesture in
            switch resolved(\.tapToClick, in: next, scope: layer)?.value {
            case let value where gesture?.requiresTap == true && value != true: next.set(true, for: \.tapToClick, in: layer)
            default: break
            }
        }
    }

    func match(dpi: Int, pointsPerCount: Double, scale: NumericScale) {
        let layer = linked(\.dpi, \.speed)
        let before = profiles.value
        var next = before
        next.set(dpi, for: \.dpi, in: layer)
        next.set(pointsPerCount, for: \.speed, in: layer)
        profiles.set(next)
        let show = profiles.value != before ? indicate : nil
        show?("Sensor · \(dpi) dpi", scale.fraction(of: Double(dpi)))
    }
}

struct PointerBar: Identifiable {
    nonisolated enum Parameter: Hashable, Sendable {
        case speed, systemSpeed, distance, acceleration, knee, rollOff, sensor, release, duration, easing, inertia

        var title: LocalizedStringResource {
            switch self {
            case .speed: "Speed"
            case .systemSpeed: "System speed"
            case .distance: "Distance"
            case .acceleration: "Acceleration"
            case .knee: "Knee"
            case .rollOff: "Roll-off"
            case .sensor: "Sensor"
            case .release: "Release"
            case .duration: "Duration"
            case .easing: "Easing"
            case .inertia: "Inertia"
            }
        }
    }

    let id: Parameter
    let field: PointerField<Double>
    let scale: NumericScale
    enum Unit {
        case multiplier
        case suffix(String)

        var label: Text {
            switch self {
            case .multiplier: Text("×")
            case .suffix(let unit): Text(verbatim: unit)
            }
        }
    }

    var unit: Unit?
    var digits = 1
    var ticks = false
    var minimum: LocalizedStringResource?
    var maximum: LocalizedStringResource?
    var recommendation: (value: Double, reason: LocalizedStringResource, apply: (() -> Void)?)?

    var suggested: Double? {
        recommendation.flatMap { suggestion in
            let atStart = field.edit.origin ?? field.edit.value
            let precision = pow(10.0, Double(digits))
            let unchanged = (atStart * precision).rounded() == (suggestion.value * precision).rounded()
            return scale.range.contains(suggestion.value) && (!unchanged || suggestion.apply != nil) ? suggestion.value : nil
        }
    }

    var reason: Text { recommendation.map { Text($0.reason) } ?? Text(id.title) }

    var format: FloatingPointFormatStyle<Double> { .number.precision(.fractionLength(0...digits)) }

    var axis: AdjustableAxis { AdjustableAxis(id.title, on: scale, format: format, unit: unit?.label) }

    func indicateChange(from previous: Double) {
        let value = field.edit.value
        let show = value != previous ? field.indicate : nil
        show?(id.title, scale.fraction(of: value))
    }

    func reset() {
        let previous = field.edit.value
        field.reset()
        indicateChange(from: previous)
    }

    func recommend() {
        switch recommendation {
        case (_, _, let action?)?: action()
        case (let value, _, nil)?:
            let previous = field.edit.value
            field.edit.set(value)
            indicateChange(from: previous)
        case nil: break
        }
    }

    private func label(_ value: Double) -> Text {
        let number = Text(value, format: format)
        return switch (minimum, maximum, unit) {
        case (let label?, _, _) where value == scale.range.lowerBound: Text(label)
        case (_, let label?, _) where value == scale.range.upperBound: Text(label)
        case (_, _, .multiplier): Text("×\(number)")
        case (_, _, .suffix(let suffix)): Text("\(number) \(suffix)")
        case (_, _, nil): number
        }
    }

    func slider(focus: FocusState<Parameter?>.Binding, active: Binding<Parameter?>) -> some View {
        let slider = ValueSlider(
            id.title, value: field.edit.editing(active, as: id), scale: scale, format: format, unit: unit?.label, minimumValueLabel: { label(scale.range.lowerBound) },
            maximumValueLabel: { label(scale.range.upperBound) }
        ).displayValue(label).reset("Reset", perform: reset).numericEntry(focus, equals: id)
        return suggested.map { slider.recommendation($0, named: "Use recommendation", reason: reason, perform: recommend) } ?? slider
    }
}

private struct PointerRow<Value: Equatable>: ViewModifier {
    let field: PointerField<Value>
    let reset: (() -> Void)?
    let detail: LocalizedStringResource?
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let marker = theme.spacing.xs
        let source = Text(verbatim: field.hint)
        let hint = detail.map { field.hint.isEmpty ? Text($0) : Text("\(source)\n\(Text($0))") } ?? source
        let row = content.panelRow().opacity(field.isDimmed ? 0.6 : 1).overlay(alignment: .leading) {
            field.isOverride ? Circle().fill(.theme(.accent)).frame(width: marker, height: marker).padding(.leading, marker).accessibilityHidden(true) : nil
        }.help(hint).accessibilityHint(hint, isEnabled: detail != nil || !field.hint.isEmpty)
        switch reset {
        case let action?:
            row.contextMenu { Button("Reset", action: action) }.accessibilityAction(named: Text("Reset"), action).highPriorityGesture(
                TapGesture().modifiers(theme.adjustment.reset).onEnded { action() })
        case nil: row
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    func pointerRow<Value>(_ field: PointerField<Value>, slider: Bool = false, reset: (() -> Void)? = nil, detail: LocalizedStringResource? = nil) -> some View {
        modifier(PointerRow(field: field, reset: slider ? nil : reset ?? field.reset, detail: detail))
    }
}
