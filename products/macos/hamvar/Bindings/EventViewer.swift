internal import AsyncAlgorithms
internal import Color
internal import CoreGraphics
internal import DequeModule
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import Pointer
internal import SwiftUI
internal import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

struct EventViewer: View {
    private enum Filter: String, Identifiable, CaseIterable, Sendable {
        case mouse = "Mouse"
        case trackpad = "Trackpad"
        case keys = "Keys"

        var id: Self { self }
    }

    private struct Entry: Identifiable {
        let id = UUID()
        let time: Date
        let source: String
        let virtual: Bool
        let input: String
        let row: String
        let binding: UUID?
        let phase: InputPhase?
        let result: String
        let refusal: String?
        let filter: Filter?
    }

    @Environment(Session.self) private var session
    @Environment(\.theme.spacing) private var spacing
    @State private var entries: Deque<Entry> = []
    @State private var filters: Set<Filter> = []
    @State private var feed: UUID? = UUID()
    @State private var selection: Entry.ID?
    @State private var failuresOnly = false

    var body: some View {
        let paused = feed == nil
        let stream = feed
        HStack(alignment: .top, spacing: spacing.md) {
            VStack(spacing: spacing.md) {
                HStack {
                    TabRow("Sources", Filter.allCases, selection: $filters) { PickerOption($0.rawValue) }.buttonSizing(.fitted)
                    Spacer()
                    Button(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill") { feed = paused ? UUID() : nil }.labelStyle(.iconOnly).help(paused ? "Resume" : "Pause")
                    Toggle("Refusals only", systemImage: "exclamationmark.triangle", isOn: $failuresOnly).toggleStyle(.button).labelStyle(.iconOnly).help("Refusals only")
                    Button("Clear", systemImage: "trash") {
                        entries.removeAll()
                        selection = nil
                        feed = paused ? nil : UUID()
                    }.labelStyle(.iconOnly).help("Clear events")
                }
                table
            }
            Divider()
            ScrollView { context }.containerRelativeFrame(.horizontal) { length, _ in length / 4 }
        }.task(id: stream) { await receive(stream) }.onDisappear {
            entries.removeAll()
            selection = nil
        }
    }

    private var table: some View {
        let visible: [Entry] = entries.filter { event in (!failuresOnly || event.refusal != nil) && (filters.isEmpty || event.filter.map(filters.contains) == true) }
        return VStack(alignment: .leading, spacing: spacing.item) {
            Table(visible, selection: $selection) {
                TableColumn("Time") { entry in Text(entry.time, format: .dateTime.minute().second().secondFraction(.fractional(3))).monospacedDigit().foregroundStyle(.theme(.secondary)) }
                TableColumn("Device") { event in
                    HStack(spacing: spacing.xs) {
                        if event.virtual { Image(systemName: "arrow.turn.down.right").foregroundStyle(.theme(.accent)).accessibilityLabel("Generated output") }
                        Text(event.source)
                    }.help(event.source)
                }
                TableColumn("Input") { Text($0.input).help($0.input) }
                TableColumn("Row") { Text($0.row).help($0.row) }
                TableColumn("Result") { entry in Text(entry.result).foregroundStyle(.theme(entry.refusal == nil ? .primary : .info)).help(entry.refusal ?? entry.result) }
            }.lineLimit(1).tableStyle(.inset).overlay {
                if visible.isEmpty {
                    Text(feed == nil ? "Paused" : failuresOnly ? "No refusals" : filters.isEmpty ? "Waiting for input" : "No matching events").foregroundStyle(.theme(.secondary)).allowsHitTesting(
                        false)
                }
            }
            if let selection, let event = visible.first(where: { $0.id == selection }) {
                HStack {
                    VStack(alignment: .leading) {
                        Text("\(event.source) · \(event.input)").fontWeight(.medium)
                        Text(event.refusal ?? "\(event.row) · \(event.result)").foregroundStyle(.theme(event.refusal == nil ? .secondary : .info)).textSelection(.enabled)
                    }
                    Spacer()
                    if let id = event.binding, session.store.preferences.bindings[row: id] != nil {
                        Button("Edit binding", systemImage: "slider.horizontal.3") {
                            session.input.selectedRow = id
                            session.navigation.present(.binding(id, phase: event.phase))
                        }
                    }
                }.panelRow(.detail)
            }
        }
    }

    private var context: some View {
        let state = session.input.context
        return VStack(spacing: spacing.section) {
            PanelSection("Front") {
                if state.application == nil, state.window == nil, state.inputSource == nil { Text("None").foregroundStyle(.theme(.secondary)).panelRow(.detail) }
                state.application.map { ApplicationLabel(bundleID: $0).panelRow(.detail) }
                state.window.map { title in Text(title).lineLimit(2).help(title).panelRow(.detail) }
                state.inputSource.map { source in Text(source).lineLimit(1).help(source).panelRow(.detail) }
            }
            PanelSection("Variables and layers") {
                if state.variables.isEmpty { Text("None").foregroundStyle(.theme(.secondary)).panelRow(.detail) }
                ForEach(state.variables.sorted(using: KeyPathComparator(\.key, comparator: String.StandardComparator.lexical)), id: \.key) { key, value in
                    LabeledContent(key) { Text(value, format: .number).monospacedDigit() }.panelRow(.detail)
                }
            }
            PanelSection("Held") {
                let symbols = session.input.modifiers.bindingSymbols
                if !symbols.isEmpty { Text(symbols).panelRow(.detail) } else if state.buttons.isEmpty, state.fingers == 0 { Text("None").foregroundStyle(.theme(.secondary)).panelRow(.detail) }
                ForEach(state.buttons.sorted(using: KeyPathComparator(\.rawValue)), id: \.self) { button in Text(InputTrigger.button(button).title).panelRow(.detail) }
                if state.fingers > 0 { Text("\(state.fingers) fingers").panelRow(.detail) }
            }
        }
    }

    private func receive(_ stream: UUID?) async {
        let capacity = session.devices.timing.capacity
        let refresh = Display.ID.main.mode?.refreshInterval ?? session.devices.timing.confirmation
        var batches = stream.map { _ in session.input.events().chunks(ofCount: capacity, or: .repeating(every: refresh)).makeAsyncIterator() }
        while let batch = await batches?.next(isolation: #isolation), !Task.isCancelled, stream == feed {
            let origin = Date.now.addingTimeInterval(-(Duration.inputTime / .seconds(1)))
            let matched = Set(batch.lazy.compactMap(\.row))
            let rows: [(UUID, String)] =
                matched.isEmpty ? [] : session.store.preferences.bindings.rules.flatMap { rule in rule.rows.lazy.filter { matched.contains($0.id) }.map { ($0.id, $0.title(in: rule)) } }
            let names = Dictionary(rows, uniquingKeysWith: { first, _ in first })
            entries.prepend(contentsOf: batch.reversed().map { entry($0, since: origin, names: names) })
            entries.removeLast(max(entries.count - capacity, 0))
        }
    }

    private func entry(_ decision: InputDecision<ActionValue>, since origin: Date, names: [UUID: String]) -> Entry {
        let event = decision.event
        let virtual = decision.isVirtual
        let physical = virtual ? decision.opening : event
        let source = physical.device.flatMap { session.devices.all[id: Device.ID(rawValue: $0)] }
        let emission = decision.emissions.first { $0.edge != .up && $0.edge != .cancel } ?? decision.emissions.first
        let output = emission?.output
        let filter: Filter? =
            switch (source?.kind, physical.trigger) {
            case (.mouse, _): .mouse
            case (.keyboard, _): .keys
            case (.trackpad, _), (_, .gesture): .trackpad
            case (_, .movement), (_, .wheel), (_, .control), (_, .button), (_, .stroke): .mouse
            case (_, .keyCode): .keys
            default: physical.trigger.usesKeyboardService ? .keys : nil
            }
        let device = virtual ? "Output" : source?.name ?? filter?.rawValue ?? "macOS"
        let input = virtual ? output.map { $0.modifiers.symbols + session.title(for: $0.action) } ?? event.trigger.title : event.modifiers.bindingSymbols + event.trigger.title
        let rule = decision.row.flatMap { names[$0] } ?? "—"
        let phase =
            switch (emission?.edge ?? event.edge, output?.phase) {
            case (.up, _): " · Released"
            case (.cancel, _): " · Cancelled"
            case (_, let phase?): " · \(phase.title)"
            case (.change, nil) where event.delta != .zero: " · \(event.delta.x.formatted()), \(event.delta.y.formatted())"
            default: ""
            }
        let result =
            switch (decision.refusal, event.edge, decision.route) {
            case (.some, _, _): "Refused"
            case (_, .cancel, _): "Cancelled"
            case (_, .up, _) where virtual: "Released"
            case _ where virtual: "Sent"
            case (_, _, .pass): "Passed"
            case (_, _, .consume): "Swallowed"
            case (_, _, .deferInput): "Held"
            case (_, _, .replay): "Replayed"
            }
        return Entry(
            time: origin.addingTimeInterval(event.timestamp / .seconds(1)), source: device, virtual: virtual, input: input + phase, row: rule, binding: decision.row, phase: output?.phase,
            result: result, refusal: decision.refusal, filter: filter)
    }
}
