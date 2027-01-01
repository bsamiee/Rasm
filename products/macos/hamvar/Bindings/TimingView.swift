internal import Algorithms
internal import AppKit
internal import Color
internal import Foundation
internal import InputMapping
internal import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct TimingView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @State private var selected: UsageReadings.Point.ID?
    @State private var baseline: InputTiming?

    var body: some View {
        @Bindable var store = session.store
        @Bindable var usage = session.usage
        let settings = store.preferences.bindings
        let timing = store.preferences.input.timing
        let candidates = session.macroCandidates
        let readings = measurements(settings, timing: timing, candidates: candidates)
        let current = readings.positions.first { $0.id == selected }
        VStack(spacing: spacing.section) {
            PanelSection {
                HStack {
                    Text("Usage").fontWeight(.medium)
                    Spacer()
                    TabRow("Period", Usage.Window.allCases, selection: $usage.window) { window in PickerOption("\(window.rawValue) days") }.buttonSizing(.fitted)
                }.panelRow()
                UsagePlot(readings: readings, selected: $selected).panelRow()
                if let point = current {
                    HStack {
                        title(of: point, in: readings)
                        Spacer()
                        Text(point.loss).monospacedDigit().fixedSize()
                        switch point.id {
                        case .binding(let id): Button("Edit", systemImage: "slider.horizontal.3") { session.navigation.present(.binding(id)) }.labelStyle(.iconOnly)
                        case .candidate(let ids): if let candidate = candidates.first(where: { $0.rows == ids }) { Button("Make macro") { session.makeMacro(from: candidate) } }
                        }
                    }.help(point.title).panelRow(.detail)
                    if case .binding(let id) = point.id {
                        let observed = usage.point(for: id)
                        VStack(alignment: .leading, spacing: spacing.xs) {
                            Text("\(observed.days) days · \(observed.begins) starts · \(observed.fires) fires · \(observed.cancellations) cancelled · \(observed.misfires) misfires")
                            if let median = observed.median {
                                Text("Median \(median.milliseconds, format: .number.precision(.fractionLength(0...1))) ms")
                                if point.estimated { Text("Estimated \(point.delay, format: .number.precision(.fractionLength(0...1))) ms at these settings") }
                            }
                        }.textRole(.caption).foregroundStyle(.theme(point.misfiring ? .info : .secondary)).panelRow(.detail)
                    }
                }
            }
            if case .binding(let id) = current?.id, let row = Binding($store.preferences.bindings[dynamicMember: \.[row: id]]) {
                TimingControls(store, row: row, suggestion: current?.suggestion).id(id)
            }
            TimingControls(store)
        }.onChange(of: selected) {
            baseline =
                switch selected {
                case .binding(let id): settings[row: id]?.timing ?? timing
                case .candidate, nil: nil
                }
        }.onChange(of: usage.window) { selected = nil }
    }

    @ContentBuilder private func title(of point: UsageReadings.Point, in readings: UsageReadings) -> some View {
        let coincident = point.frequency > 0 ? readings.positions.filter { $0.frequency > 0 && $0.x == point.x && $0.y == point.y } : []
        if coincident.count > 1 {
            Menu {
                ForEach(coincident) { match in Button("\(match.title) · \(match.loss)") { selected = match.id } }
            } label: {
                Text("\(point.title) +\(coincident.count - 1)").lineLimit(1)
            }.help("Choose another item at this point")
        } else {
            Text(point.title).lineLimit(1)
        }
    }

    private func measurements(_ settings: BindingSettings, timing: InputTiming, candidates: [Usage.Candidate]) -> UsageReadings {
        let measurements = settings.rules.flatMap { rule in
            rule.rows.map { row in
                let point = session.usage.point(for: row.id)
                let value = row.timing ?? timing
                let base = selected == .binding(row.id) ? baseline ?? value : value
                return UsageReadings.Point(row: row, in: rule, observed: point, baseline: base, current: value)
            }
        }
        let titles = candidates.isEmpty ? [:] : Dictionary(measurements.lazy.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let sequences = candidates.map { candidate in
            let title = candidate.rows.compactMap { titles[.binding($0)] }.joined(separator: " → ")
            return UsageReadings.Point(id: .candidate(candidate.rows), title: title, frequency: candidate.perDay, delay: candidate.duration.milliseconds)
        }
        return UsageReadings(positions: (measurements + sequences).sorted(using: KeyPathComparator(\.frequency))[...])
    }
}

nonisolated enum TimingThreshold: CaseIterable, Sendable {
    case distance
    case pause
    case held
    case alone
    case chord
    case doublePress
    case debounce

    static func priority(for row: InputBinding<ActionValue>, timing: InputTiming) -> [Self] {
        let first: [Self] =
            switch row.trigger {
            case .chord: [.chord]
            case .sequence where timing.sequence == nil: [.doublePress]
            case .stroke where timing.strokeTolerance == nil: [.distance]
            default: []
            }
        let used = row.outputs.lazy.flatMap { output -> [Self] in
            switch output.phase {
            case .held: [.held]
            case .delayed, .cancelled: timing.delay == nil ? [.held] : []
            case .alone: [.alone]
            case .doublePress: [.doublePress]
            case .left, .right, .up, .down:
                switch row.trigger {
                case .wheel: [.pause]
                default: [.distance, .pause]
                }
            default: []
            }
        }
        return chain(first, used).uniqued(on: \.self)
    }

    var setting: (label: LocalizedStringResource, field: WritableKeyPath<InputTiming, Double>, limits: ClosedRange<Double>) {
        switch self {
        case .distance: ("Drag distance", \.dragDistance, 4...80)
        case .pause: ("Step pause", \.stepPause.milliseconds, 0...300)
        case .held: ("Long press", \.longPress.milliseconds, 150...1500)
        case .alone: ("Tap alone", \.tapAlone.milliseconds, 100...3000)
        case .chord: ("Chord", \.chord.milliseconds, 10...200)
        case .doublePress: ("Double press", \.doublePress.milliseconds, 100...800)
        case .debounce: ("Debounce", \.debounce.milliseconds, 0...100)
        }
    }

    func scale(neutral: Double? = nil) -> NumericScale { NumericScale(in: setting.limits, step: 1, neutral: neutral) }
}

struct TimingControls: View {
    @Edited private var value: InputTiming?
    private let row: InputBinding<ActionValue>?
    private let defaults: InputTiming
    private let suggestion: UsageReadings.Suggestion?

    init(_ store: SettingsStore, row: Binding<InputBinding<ActionValue>>? = nil, suggestion: UsageReadings.Suggestion? = nil) {
        @Bindable var settings = store
        let shared = $settings.preferences.input.timing
        _value = Edited(row?.timing ?? Binding(shared), onEditingChanged: store.editingChanged)
        self.row = row?.wrappedValue
        defaults = row == nil ? InputSettings.defaults : shared.wrappedValue
        self.suggestion = suggestion
    }

    private var effective: EditSession<InputTiming> { $value.part(\.[default: defaults]) }

    var body: some View {
        PanelSection(row == nil ? "Shared timing" : nil) {
            if row != nil {
                Toggle("Override timing", isOn: enabled($value.binding, default: defaults)).help("Use a separate set of thresholds for this binding. Turn off to follow shared timing.").panelRow()
            }
            controls.foregroundStyle(.theme(value == nil ? .secondary : .primary))
        }
    }

    @ContentBuilder private var controls: some View {
        let source = effective.binding
        let timing = effective.value
        let priority = row.map { TimingThreshold.priority(for: $0, timing: timing) } ?? []
        ForEach(priority, id: \.self) { threshold in slider(threshold) }
        let other = TimingThreshold.allCases.filter { !priority.contains($0) }
        let remaining = ForEach(other, id: \.self) { threshold in slider(threshold) }
        if priority.isEmpty { remaining } else { DisclosureGroup("Other thresholds") { remaining }.panelRow() }
        DisclosureGroup("Sequence, delay, repeat and stroke") {
            duration("Sequence gap", value: source.sequence, inherited: timing.doublePress)
            duration("Delayed action", value: source.delay, inherited: timing.longPress)
            duration("Repeat interval", value: source.repeatInterval, inherited: .seconds(NSEvent.keyRepeatInterval)).help("When off, use repeat events from the device")
            if let interval = timing.repeatInterval, interval > .zero { duration("Repeat delay", value: source.repeatDelay, inherited: interval) }
            HStack {
                Toggle("Stroke tolerance", isOn: enabled(source.strokeTolerance, default: timing.dragDistance))
                TextField("Points", value: source.strokeTolerance[dynamicMember: \.[default: timing.dragDistance][within: 0...Double.greatestFiniteMagnitude]], format: .number).foregroundStyle(
                    .theme(timing.strokeTolerance == nil ? .secondary : .primary))
                Text("pt")
            }
        }.panelRow()
    }

    @ContentBuilder private func slider(_ threshold: TimingThreshold) -> some View {
        let (label, field, _) = threshold.setting
        let reset = defaults[keyPath: field]
        let value = effective.part(field)
        let slider = ValueSlider(label, value: value, scale: threshold.scale(neutral: reset)).displayValue { value in
            switch threshold {
            case .debounce where value == 0: Text("Off")
            case .distance: Text("\(value, format: .number) pt")
            default: Text("\(value, format: .number) ms")
            }
        }.reset("Reset") { value.set(reset) }
        Group {
            switch suggestion {
            case let proposal? where proposal.threshold == threshold:
                slider.recommendation(proposal.setting, named: "Reduce delay", reason: Text("Estimated from this binding’s observed delay")) { value.set(proposal.setting) }
            default: slider
            }
        }.theme { $0.slider.layout = .centered(showsTicks: false) }.undoable(nil).panelRow()
    }

    private func duration(_ label: LocalizedStringResource, value: Binding<Duration?>, inherited: Duration) -> some View {
        HStack {
            Toggle(label, isOn: enabled(value, default: inherited))
            TextField("Milliseconds", value: value[dynamicMember: \.[default: inherited].milliseconds], format: .number).foregroundStyle(.theme(value.wrappedValue == nil ? .secondary : .primary))
            Text("ms")
        }
    }

    private func enabled<Value>(_ value: Binding<Value?>, default inherited: Value) -> Binding<Bool> { Binding(get: { value.wrappedValue != nil }, set: { value.wrappedValue = $0 ? inherited : nil }) }
}
