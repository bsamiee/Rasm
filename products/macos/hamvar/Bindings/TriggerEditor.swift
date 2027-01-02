internal import Canvas
internal import CasePathsCore
internal import Color
internal import CoreGraphics
private import Files
internal import Foundation
internal import InputMapping
internal import Interface
internal import Keyboard
internal import SwiftUI
private import Tagged
private import Trackpad
private import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

struct TriggerEditor: View {
    @Binding var row: TriggerBinding<ActionValue>

    @Environment(Session.self) private var session
    @Environment(\.theme.symbols) private var symbols
    @State private var permitted = CGEventFlags()

    var body: some View {
        PanelSection(rows: Theme.panel.menu.row) {
            HStack {
                TriggerMenu { trigger in
                    row.replaceTrigger(with: trigger)
                } label: {
                    TriggerLabel(trigger: row.trigger, modifiers: row.required)
                }
                RecordButton(target: .replace(row.id))
                Toggle("Enabled", isOn: $row.enabled).labelsHidden()
            }
            TriggerParameters(trigger: $row.trigger)
            compound
            DisclosureGroup("Options") {
                Picker("Stage", selection: $row.stage) { ForEach(MappingStage.allCases, id: \.self) { Text($0.title).tag($0) } }.help(row.stage.hint)
                Picker("Input", selection: $row.disposition) { ForEach(BindingDisposition.allCases, id: \.self) { Text($0.title).tag($0) } }
                Picker("Window", selection: $row.target) { ForEach(ActionTarget.allCases, id: \.self) { Text($0.title).tag($0) } }
                Toggle("Match an integer value", isOn: $row.integerValue.isPresent(or: 0))
                Binding($row.integerValue).map { TextField("Integer value", value: $0, format: .number.grouping(.never)) }
                Toggle("Match all modifier combinations", isOn: $row.mandatoryAny)
                ModifierPicker("Needs", selection: $row.required, summary: modifiers).disabled(row.mandatoryAny)
                Group {
                    Toggle(
                        "Allow any extra modifier",
                        isOn: Binding(
                            get: { row.allowed == nil },
                            set: { enabled in
                                permitted = row.allowed ?? permitted
                                row.allowed = enabled ? nil : permitted
                            }))
                    Binding($row.allowed).map { ModifierPicker("Allows", selection: $0, summary: modifiers) }
                }.disabled(row.mandatoryAny || row.stage == .simpleModifications)
            }
            row.trigger.leaves.first { $0.is(\.keyCode) && !session.store.keyboard.keysWithoutDevice }.map { _ in
                Button {
                    session.navigation.show(.keyboards)
                    session.navigation.panels.detach()
                } label: {
                    Label("Turn on Keys with no device for Mac key codes", systemImage: symbols.shortcuts.name).foregroundStyle(.theme(.info))
                }.buttonStyle(.menuRow(dismissesPanel: false))
            }
            session.input.router.binding(for: row, observed: session.input.lastInput).map { winner in
                winner.id == row.id
                    ? nil
                    : Button {
                        session.input.selectedRow = winner.id
                        session.navigation.present(.binding(winner.id))
                    } label: {
                        Label("Currently matched by \(winner.title)", systemImage: "arrow.triangle.branch").foregroundStyle(.theme(.info))
                    }.buttonStyle(.menuRow(dismissesPanel: false)).help("Show the binding that wins with these modifiers and the current input context")
            }
        }
    }

    @ContentBuilder private func modifiers(_ flags: CGEventFlags) -> some View { if flags.isEmpty { Text("None") } else { ShortcutBadge([flags.modifierSymbols]) } }

    @ContentBuilder private var compound: some View {
        let trigger = $row.trigger
        switch (trigger[case: \.chord], trigger[case: \.sequence]) {
        case (let members?, _): combination(members, isChord: true)
        case (nil, let members?): combination(members, isChord: false)
        case (nil, nil):
            HStack {
                TriggerMenu { next in
                    row.replaceTrigger(with: .chord([row.trigger, next]))
                } label: {
                    Text("Chord with")
                }
                TriggerMenu { next in
                    row.replaceTrigger(with: .sequence([row.trigger, next]))
                } label: {
                    Text("Followed by")
                }
            }.rowMetrics(.detail)
        }
    }

    private func combination(_ members: Binding<[Trigger]>, isChord: Bool) -> some View {
        VStack(alignment: .leading) {
            Picker("Combine", selection: Binding(get: { isChord }, set: { row.replaceTrigger(with: row.trigger.regrouped(as: $0)) })) {
                Text("Chord").tag(true)
                Text("Sequence").tag(false)
            }.pickerStyle(.segmented)
            ReorderableList(values: members, collapse: { row.replaceTrigger(with: $0) }) { member in
                VStack(alignment: .leading) {
                    HStack {
                        TriggerMenu { replacement in
                            member.wrappedValue = replacement
                        } label: {
                            TriggerLabel(trigger: member.wrappedValue)
                        }
                        RecordButton(target: .member(row.id, in: row.trigger) { member.wrappedValue = $0 })
                    }
                    TriggerParameters(trigger: member)
                }
            } actions: { member in
                Button("Use only this input") { row.replaceTrigger(with: member.wrappedValue) }
            }
            TriggerMenu { input in
                members.wrappedValue.append(input)
            } label: {
                Label("Add input", systemImage: symbols.add.name)
            }
            isChord
                ? Group {
                    let options = $row.chordOptions[dynamicMember: \.[omitting: ChordOptions()]]
                    order("Press order", selection: options.pressOrder)
                    order("Release order", selection: options.releaseOrder)
                    Picker("End on", selection: options.endsOn) { ForEach(ChordOptions.Release.allCases, id: \.self) { Text($0.title).tag($0) } }
                    Toggle("Allow other inputs between presses", isOn: options.allowsInterruption)
                } : nil
        }.rowMetrics(.detail)
    }

    private func order(_ title: LocalizedStringResource, selection: Binding<ChordOptions.Order>) -> some View {
        Picker(title, selection: selection) { ForEach(ChordOptions.Order.allCases, id: \.self) { Text($0.title).tag($0) } }
    }
}

private struct TriggerParameters: View {
    @Binding var trigger: Trigger
    @Environment(Session.self) private var session
    @Environment(\.chartStyle.plotAspectRatio) private var ratio
    @State private var counts: [Int] = []

    var body: some View {
        Group {
            $trigger[case: \.gesture].map { gesture in
                let fingers = gesture.fingers
                return Group {
                    switch gesture.wrappedValue.0.fingerCounts(recognized: counts) {
                    case nil: NumberField("Fingers", value: fingers.real, scale: .init(in: 1 ... .infinity, step: 1), showsStepper: true)
                    case let available?:
                        SearchPicker("Fingers", available.map { Identified($0, id: \.self) }, selection: .init(fingers), prompt: "\(fingers.wrappedValue) unavailable") { count in
                            PickerOption(count.id.formatted())
                        }.task { counts = await session.windows.settings.input.multitouch.recognition.supportedFingerCounts.sorted() }
                    }
                }
            }
            $trigger[case: \.key].map { key in
                HStack {
                    number("Usage page", key.page)
                    number("Usage", key.usage)
                }
            }
            $trigger[case: \.anyUsage].map { number("Usage page", $0) }
            $trigger[case: \.control, \.axis, \.keyCode].map { number("Number", $0) }
            $trigger[case: \.stroke].map { path in
                StrokePad(points: path) { Label("Draw the trigger here", systemImage: "scribble") }.aspectRatio(ratio, contentMode: .fit).accessibilityLabel("Drawn stroke").help(
                    "Drag to replace the stroke. The dot marks its start. Perform the stroke with a button that passes through.")
            }
        }.rowMetrics(.detail)
    }

    private func number(_ title: LocalizedStringResource, _ value: Binding<UInt16>) -> some View {
        NumberField(title, value: value.real, scale: .init(in: Double(UInt16.min)...Double(UInt16.max), step: 1), format: FloatingPointFormatStyle<Double>.number.grouping(.never))
    }
}
