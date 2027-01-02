private import Color
private import CoreGraphics
private import Desktop
private import Files
internal import Foundation
private import Host
private import IdentifiedCollections
private import InputMapping
private import Interface
private import Keyboard
private import Pointer
internal import SwiftUI
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct EventViewer: View {
    private struct Entry: Identifiable {
        let id = UUID()
        let time: Date
        let decision: InputRouter<ActionValue>.Decision
        let source: (name: String, symbol: String, kind: DeviceModel.Category)?
        let match: (name: String, binding: TriggerBinding<ActionValue>)?

        var emission: InputRouter<ActionValue>.Emission? { decision.emissions.first { $0.edge != .up && $0.edge != .cancel } ?? decision.emissions.first }
        var category: DeviceModel.Category? {
            switch (source?.kind, decision.start.trigger) {
            case (.mouse, _): .mouse
            case (.keyboard, _): .keyboard
            case (.trackpad, _), (_, .gesture): .trackpad
            case (_, .movement), (_, .wheel), (_, .anyWheel), (_, .control), (_, .button), (_, .stroke), (_, .anyButton): .mouse
            case (_, .keyCode), (_, .key), (_, .anyKey), (_, .anyUsage): .keyboard
            case (_, .chord), (_, .sequence): decision.start.trigger.isKeyboardInput ? .keyboard : nil
            case (_, .axis), (_, .application), (_, .device): nil
            }
        }

        var device: (title: Text, symbol: String) {
            switch (decision.isVirtual, source, category) {
            case (true, _, _): (Text("Output"), "arrow.turn.down.right")
            case (_, let source?, _): (Text(source.name), source.symbol)
            case (_, _, let kind?): (Text(kind.title), kind.symbol)
            case (false, nil, nil): (Text("macOS"), DeviceModel.Category.mac.symbol)
            }
        }

        func result(using symbols: ControlSymbols) -> (title: LocalizedStringResource, symbol: String) {
            switch (decision.refusal, decision.event.edge, decision.route) {
            case (.some, _, _): ("Refused", symbols.warning.name)
            case (_, .cancel, _): ("Cancelled", "xmark.circle")
            case (_, .up, _) where decision.isVirtual: ("Released", "arrow.up")
            case _ where decision.isVirtual: ("Sent", "arrow.turn.down.right")
            case (_, _, .pass): ("Passed", "arrow.right")
            case (_, _, .consume): ("Swallowed", "hand.raised")
            case (_, _, .deferInput): ("Held", "pause")
            case (_, _, .replay): ("Replayed", "arrow.clockwise")
            }
        }

        @MainActor var row: Text {
            switch match {
            case nil: Text("—")
            case let match? where match.name.isEmpty: Text(match.binding.title)
            case let match?: Text("\(match.name) · \(match.binding.title)")
            }
        }
    }

    @Environment(Session.self) private var session
    @Environment(\.theme) private var theme
    @Environment(\.renderActivityPolicy) private var activity
    @State private var filters: Set<DeviceModel.Category> = []
    @State private var showsFailuresOnly = false

    var body: some View {
        HStack(alignment: .top, spacing: theme.spacing.md) {
            LogTable(
                capacity: session.devices.timing.capacity, interval: Display.ID.main.refreshInterval ?? activity.saving.frameInterval.map(Duration.seconds) ?? ContinuousClock().minimumResolution,
                empty: empty, stream: session.input.events(capacity:), rows: entries,
                including: { event in (!showsFailuresOnly || event.decision.refusal != nil) && (filters.isEmpty || event.category.map(filters.contains) == true) }
            ) {
                TabRow("Sources", [DeviceModel.Category.mouse, .trackpad, .keyboard].map { Identified($0, id: \.self) }, selection: .init($filters)) { category in
                    PickerOption(String(localized: category.id.title), icon: .system(category.id.symbol))
                }.buttonSizing(.fitted).labelStyle(.iconOnly)
                Toggle("Refusals only", systemImage: theme.symbols.warning.name, isOn: $showsFailuresOnly).toggleStyle(.button).labelStyle(.iconOnly).help("Refusals only")
            } columns: {
                TableColumn("Time") { entry in Text(entry.time, format: .dateTime.minute().second().secondFraction(.fractional(3))).monospacedDigit().foregroundStyle(.theme(.secondary)) }
                TableColumn("Device") { event in
                    let device = event.device
                    Label {
                        device.title
                    } icon: {
                        Image(systemName: device.symbol)
                    }.help(device.title)
                }
                TableColumn("Input") { input($0) }
                TableColumn("Row") { $0.row.help($0.row) }
                TableColumn("Result") { event in
                    let result = event.result(using: theme.symbols)
                    Label(result.title, systemImage: result.symbol).foregroundStyle(.theme(event.decision.refusal == nil ? .primary : .info)).help(
                        event.decision.refusal.map(Text.init(verbatim:)) ?? Text(result.title))
                }
            } detail: { event in
                VStack(alignment: .leading) {
                    HStack {
                        event.device.title
                        input(event)
                        Spacer()
                        event.decision.bindingID.flatMap { session.store.snapshot[binding: $0] }.map { binding in
                            Button("Edit binding", systemImage: "slider.horizontal.3") {
                                session.input.selectedRow = binding.id
                                session.navigation.present(.binding(binding.id, phase: event.emission?.output.phase))
                            }
                        }
                    }
                    switch event.decision.refusal {
                    case let reason?: Text(reason).foregroundStyle(.theme(.info)).textSelection(.enabled)
                    case nil:
                        HStack {
                            event.row
                            Text(event.result(using: theme.symbols).title)
                        }.foregroundStyle(.theme(.secondary)).textSelection(.enabled)
                    }
                }.modifier(RowMetrics.detail)
            }
            Divider()
            ScrollView { context }.frame(width: theme.panels.sidebarWidth)
        }
    }

    private var empty: Text {
        switch (showsFailuresOnly, filters.isEmpty) {
        case (true, _): Text("No refusals")
        case (_, true): Text("Waiting for input")
        case (_, false): Text("No matching events")
        }
    }

    private func input(_ entry: Entry) -> some View {
        let event = entry.decision.event
        let emission = entry.emission
        return HStack(spacing: theme.spacing.xs) {
            switch (entry.decision.isVirtual, emission?.output) {
            case (true, let output?): OutputLabel(output: output)
            case (false, _), (true, nil): TriggerLabel(trigger: event.trigger, modifiers: event.modifiers)
            }
            switch (emission?.edge ?? event.edge, emission?.output.phase) {
            case (.up, _): Text("Released")
            case (.cancel, _): Text("Cancelled")
            case (_, let phase?): Text(phase.title)
            case (.change, nil) where event.delta != .zero: Text("\(event.delta.x, format: .number), \(event.delta.y, format: .number)")
            case (.down, nil), (.change, nil), (.pulse, nil): EmptyView()
            }
        }
    }

    private var context: some View {
        let state = session.input.context
        let none = Text("None").foregroundStyle(.theme(.secondary))
        return VStack(spacing: theme.spacing.section) {
            PanelSection("Front", rows: .detail) {
                state.application == nil && state.window == nil && state.inputSource == nil ? none : nil
                state.application.map { ApplicationLabel(bundleID: $0) }
                state.window.map { Text($0).help($0) }
                state.inputSource.map { source in
                    let name = KeyboardLayout.InputSource.source(id: source)?.localizedName
                    let title = name.map(Text.init(verbatim:)) ?? Text("Unavailable input source")
                    return title.help(title)
                }
            }
            PanelSection("Variables and layers", rows: .detail) {
                state.variables.isEmpty ? none : nil
                ForEach(state.variables.sorted(using: KeyPathComparator(\.key, comparator: String.StandardComparator.lexical)), id: \.key) { key, value in
                    LabeledContent(key) { Text(value.description).monospacedDigit() }
                }
            }
            PanelSection("Held", rows: .detail) {
                let modifiers = session.input.modifiers
                modifiers.isEmpty ? nil : ShortcutBadge([modifiers.modifierSymbols])
                modifiers.isEmpty && state.buttons.isEmpty && state.fingers == 0 ? none : nil
                ForEach(state.buttons.sorted(using: KeyPathComparator(\.rawValue)), id: \.self) { button in TriggerLabel(trigger: .button(button)) }
                state.fingers > 0 ? Text("\(state.fingers) fingers") : nil
            }
        }
    }

    private func entries(_ batch: [InputRouter<ActionValue>.Decision]) -> [Entry] {
        let origin = Date.now.addingTimeInterval(-(Duration.inputTime / .seconds(1)))
        let matched = Set(batch.compactMap(\.bindingID))
        let rows = session.store.snapshot.rules.flatMap { rule in rule.bindings.filter { matched.contains($0.id) }.map { ($0.id, (rule.name, $0)) } }
        let bindings = Dictionary(rows, uniquingKeysWith: { first, _ in first })
        return batch.map { decision in
            let device = decision.start.device.flatMap { session.devices.all[id: Device.ID(rawValue: $0)] }
            return Entry(
                time: origin.addingTimeInterval(decision.event.timestamp / .seconds(1)), decision: decision, source: device.map { ($0.name, $0.symbol, $0.kind) },
                match: decision.bindingID.flatMap { bindings[$0] })
        }
    }
}
