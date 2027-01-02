internal import Algorithms
internal import CasePathsCore
internal import CoreHID
private import Files
internal import Foundation
private import HIDDevices
private import Host
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import Pointer
internal import SwiftUI
private import Trackpad
private import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

struct TriggerMenu<Title: View>: View {
    private struct Choice: Identifiable {
        let id: Trigger
        let title: String
        let sources: [String]
    }

    let select: (Trigger) -> Void
    @ContentBuilder let label: () -> Title

    @Environment(Session.self) private var session
    @Environment(\.theme.panels) private var panels
    @Environment(\.theme.spacing) private var spacing
    @State private var isOpen = false
    @State private var counts: [Int] = []
    @State private var number: UInt16?

    var body: some View {
        Button {
            isOpen = true
        } label: {
            label()
        }.popover(isPresented: $isOpen) {
            let last = session.input.lastInput?.trigger
            VStack(alignment: .leading, spacing: spacing.sm) {
                last.map { last in Button("Use last input \(last.title)", systemImage: last.symbol) { choose(last) } }
                SearchPicker("Trigger", choices, selection: .init(onSelect: choose)) { item in
                    PickerOption(item.title, subtitle: item.sources.isEmpty ? nil : item.sources.formatted(.list(type: .and)), icon: .system(item.id.symbol))
                }.searchPickerStyle(.inline(isSearchable: true, isExpanded: true))
                Divider()
                HStack {
                    Button("HID usage") { choose(Trigger(last?.usage ?? .keyboardOrKeypad(.keyboardSpacebar))) }
                    Button("Key number") { choose(.keyCode(last?[case: \.keyCode] ?? Key.Special.space.codes.key)) }
                    Button("Axis number") { choose(.axis(last?[case: \.axis] ?? HIDUsage.GenericDesktopUsage.x.rawValue)) }
                }
                HStack {
                    TextField("Control number", value: $number, format: .number.grouping(.never))
                    number.map { value in Button("Use control") { choose(.control(value)) } }
                }
            }.padding(spacing.md).frame(width: panels.popoverIdealWidth, height: panels.choiceMaxHeight).task {
                number = last?[case: \.control]
                counts = await session.windows.settings.input.multitouch.recognition.supportedFingerCounts.sorted()
            }
        }
    }

    private var choices: [Choice] {
        let devices = session.devices.all.flatMap { device in device.inputs.map { (trigger: $0, name: device.name) } }
        let names = Dictionary(grouping: devices, by: \.trigger).mapValues { $0.map(\.name) }
        let controls = Set(session.store.snapshot.bindings.lazy.flatMap(\.trigger.controls)).sorted()
        let fingers = max(session.input.context.fingers, 1)
        let gestures = ContactGesture.allCases.flatMap { kind -> [Trigger] in (kind.fingerCounts(recognized: counts) ?? [fingers]).map { .gesture(kind, fingers: $0) } }
        let keys = HIDUsage.KeyboardOrKeypadUsage.keyboardA.rawValue...HIDUsage.KeyboardOrKeypadUsage.keyboardRightGUI.rawValue
        let sources: [[Trigger]] = [
            [.anyKey, .anyUsage(page: session.input.lastInput?.trigger.usage?.page ?? HIDUsage.KeyboardOrKeypadUsage.page), .anyButton, .anyWheel, .movement, .stroke([])], devices.map(\.trigger),
            controls.map(Trigger.control), MouseButton.quartzButtons.map(Trigger.button), ScrollAxis.allCases.map(Trigger.wheel), gestures, DeviceEvent.allCases.map(Trigger.device),
            ApplicationEvent.allCases.map(Trigger.application), keys.compactMap(HIDUsage.KeyboardOrKeypadUsage.init(rawValue:)).map { Trigger(.keyboardOrKeypad($0)) },
            Modifier.allCases.map { Trigger($0.usage) }, MediaKey.allCases.map { Trigger($0.usage) }, Key.Special.allCases.map { .keyCode($0.codes.key) }
        ]
        return sources.joined().uniqued().map { Choice(id: $0, title: $0.title, sources: names[$0] ?? []) }
    }

    private func choose(_ trigger: Trigger) {
        isOpen = false
        select(trigger)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Device {
    @MainActor fileprivate var inputs: some Sequence<Trigger> {
        entry.usages.values.compactMap { usage -> Trigger? in
            switch (entry.kind, usage) {
            case (.controller, .genericDesktop(let axis?)): .axis(axis.rawValue)
            case (_, .genericDesktop(.x)), (_, .genericDesktop(.y)): .movement
            case (_, .genericDesktop(.wheel)): .wheel(.vertical)
            case (_, .consumer(.acPan)): .wheel(.horizontal)
            case (_, .keyboardOrKeypad(.some)), (_, .consumer(.some)): Trigger(usage)
            default: nil
            }
        }.uniqued()
    }
}
