private import AppKit
private import Color
private import Files
internal import Foundation
internal import InputMapping
private import Interface
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct TimingView: View {
    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @State private var selected: UsagePlot.Point.ID?
    @State private var baseline: BindingTiming?

    var body: some View {
        @Bindable var store = session.store
        @Bindable var settings = session.settings
        let policy = session.usage.policy
        let points = measurements()
        let current = points.first { $0.id == selected }
        VStack(spacing: spacing.section) {
            PanelSection(rows: Theme.panel.menu.row) {
                HStack {
                    Text("Usage").fontWeight(.medium)
                    Spacer()
                    TabRow("Period", Usage.Window.allCases, selection: .init($settings.window)) { window in PickerOption(String(localized: "\(window.rawValue) days")) }.buttonSizing(.fitted)
                }
                UsagePlot(points: points, selected: $selected, budget: policy.dailyDelayBudget, apply: apply)
                current.map { current in
                    Group {
                        HStack {
                            Text(current.title).lineLimit(1).help(current.title)
                            Spacer()
                            Text(current.loss).monospacedDigit()
                            switch current.id {
                            case .binding(let id): Button("Edit", systemImage: "slider.horizontal.3") { session.navigation.present(.binding(id)) }.labelStyle(.iconOnly)
                            case .candidate(let ids): session.macroCandidates.first { $0.usage.id == ids }.map { Button("Make macro", action: $0.create) }
                            }
                        }.rowMetrics(.detail)
                        current.measurement.map { measurement in
                            let observation = measurement.observation
                            return Group {
                                Grid(alignment: .leading, horizontalSpacing: spacing.md, verticalSpacing: spacing.xs) {
                                    GridRow {
                                        Text("\(observation.days) days")
                                        Text("\(observation.begins) starts")
                                        Text("\(observation.fires) fires")
                                    }
                                    GridRow {
                                        Text("\(observation.cancellations) cancelled")
                                        Text("\(observation.misfires) misfires")
                                        observation.median.map { Text("Median \($0, format: .units(allowed: [.milliseconds], width: .narrow))") }
                                    }
                                }.monospacedDigit().textRole(.caption).rowMetrics(.detail)
                                measurement.isEstimated ? Text("Estimated \(current.delay, format: .number) ms at these settings").textRole(.caption) : nil
                                observation.isMisfiring
                                    ? Text("More than \(policy.misfireShare, format: .percent) of actions were undone within \(policy.undoWindow.upperBound, format: .units(width: .wide)).")
                                        .foregroundStyle(.theme(.info)).rowMetrics(.detail) : nil
                            }
                        }
                    }
                }
            }
            current?.measurement.flatMap { measurement in
                let id = measurement.observation.id
                return Binding($store.snapshot[dynamicMember: \.[binding: id]]).map { TimingControls(scope: .binding($0), suggestion: measurement.suggestion).id(id) }
            }
            TimingControls(scope: .shared)
        }.onChange(of: selected) {
            baseline =
                switch selected {
                case .binding(let id): store.snapshot[binding: id]?[timing: store.snapshot.timing]
                case .candidate, nil: nil
                }
        }.onChange(of: settings.window) { selected = nil }
    }

    private func measurements() -> [UsagePlot.Point] {
        let store = session.store
        let bindings = store.snapshot.rules.flatMap { rule in
            rule.bindings.map { row in
                let timing = row[timing: store.snapshot.timing]
                return UsagePlot.Point.binding(
                    row: row, in: rule, observed: session.usage.point(for: row.id), baseline: selected == .binding(row.id) ? baseline ?? timing : timing, current: timing,
                    budget: session.usage.policy.dailyDelayBudget)
            }
        }
        return bindings
            + session.macroCandidates.map { suggestion in
                UsagePlot.Point(id: .candidate(suggestion.usage.id), title: suggestion.name, frequency: suggestion.usage.perDay, delay: suggestion.usage.duration / .milliseconds(1))
            }
    }

    private func apply(_ proposal: UsagePlot.Suggestion) { session.store.snapshot[binding: proposal.binding]?.overrides[proposal.threshold] = proposal.setting }
}

struct TimingControls: View {
    enum Scope {
        case binding(Binding<TriggerBinding<ActionValue>>)
        case shared
    }

    let scope: Scope
    var suggestion: UsagePlot.Suggestion?
    @Environment(Session.self) private var session

    var body: some View {
        @Bindable var store = session.store
        let shared = $store.snapshot.timing
        switch scope {
        case .binding(let row):
            let defaults = shared.wrappedValue
            let source = row[dynamicMember: \.[timing: defaults]]
            PanelSection("Override timing", rows: Theme.panel.menu.row) {
                controls(source, defaults: defaults, row: row.wrappedValue)
                Button("Reset") { row.wrappedValue.overrides = .init() }.disabled(row.wrappedValue.overrides.isEmpty)
            }
        case .shared: PanelSection("Shared timing", rows: Theme.panel.menu.row) { controls(shared, defaults: BindingTiming(), row: nil) }
        }
    }

    @ContentBuilder private func controls(_ source: Binding<BindingTiming>, defaults: BindingTiming, row: TriggerBinding<ActionValue>?) -> some View {
        let timing = source.wrappedValue
        let edit = EditSession(source, onEditingChanged: session.store.editing)
        let optional: Set<BindingTiming.Threshold> = [.sequence, .repeatDelay, .repeatInterval, .sampling, .strokeTolerance]
        let priority = row?.thresholds(under: timing).filter { !optional.contains($0) } ?? []
        ForEach(priority, id: \.self) { threshold in slider(threshold, edit: edit, defaults: defaults) }
        let remaining = ForEach(BindingTiming.Threshold.allCases.filter { !priority.contains($0) && !optional.contains($0) }, id: \.self) { threshold in
            slider(threshold, edit: edit, defaults: defaults)
        }
        if priority.isEmpty { remaining } else { DisclosureGroup("Other thresholds") { remaining } }
        DisclosureGroup("Sequence, delay, repeat and stroke") {
            duration(BindingTiming.Threshold.sequence.title, source.sequence, inherited: timing.doublePress)
            duration(BindingTiming.Threshold.sampling.title, source.sampling, inherited: .zero)
            duration(BindingTiming.Threshold.repeatInterval.title, source.repeatInterval, inherited: .seconds(NSEvent.keyRepeatInterval)).help("When off, use repeat events from the device")
            timing.repeatInterval.map { interval in interval > .zero ? duration(BindingTiming.Threshold.repeatDelay.title, source.repeatDelay, inherited: interval) : nil }
            HStack {
                Toggle(BindingTiming.Threshold.strokeTolerance.title, isOn: source.strokeTolerance.isPresent(or: timing.dragDistance))
                NumberField("Points", value: source.strokeTolerance[dynamicMember: \.[default: timing.dragDistance]], scale: .init(in: 0 ... .infinity), unit: Text("pt"))
            }
        }
    }

    private func slider(_ threshold: BindingTiming.Threshold, edit: EditSession<BindingTiming>, defaults: BindingTiming) -> some View {
        let reset = defaults[threshold: threshold]
        let value = edit.part(\.[threshold: threshold])
        let proposal = suggestion.flatMap { $0.threshold == threshold ? $0 : nil }
        return ValueSlider(
            threshold.title, selection: .value(value), scale: .init(in: threshold.limits, step: 1, neutral: reset),
            display: { number in
                switch (threshold, threshold.unit) {
                case (.debounce, _) where number == 0: Text("Off")
                case (_, .points): Text("\(number, format: .number) pt")
                case (_, .milliseconds): Text("\(number, format: .number) ms")
                }
            },
            reset: (
                Text("Reset"),
                {
                    switch scope {
                    case .binding(let row): row.wrappedValue.overrides[threshold] = nil
                    case .shared: value.set(reset)
                    }
                }
            ), recommendation: proposal.map { option in (option.setting, Text("Reduce delay"), Text("Estimated from this binding’s observed delay"), { @MainActor in value.set(option.setting) }) }
        ).theme { $0.slider.layout = .centered(showsTicks: false) }.undoable(nil)
    }

    private func duration(_ label: LocalizedStringResource, _ source: Binding<Duration?>, inherited: Duration) -> some View {
        HStack {
            Toggle(label, isOn: source.isPresent(or: inherited))
            NumberField("Milliseconds", value: source[dynamicMember: \.[default: inherited]].units(of: .milliseconds(1)), scale: .durations(in: .milliseconds(1)), unit: Text("ms")).foregroundStyle(
                .theme(source.wrappedValue == nil ? .secondary : .primary))
        }
    }
}
