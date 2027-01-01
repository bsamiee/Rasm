internal import Algorithms
internal import CasePathsCore
internal import Color
internal import CoreGraphics
internal import CoreHID
internal import Foundation
internal import HIDDevices
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import Pointer
internal import SwiftUI
internal import Trackpad

// --- [TYPES] ---------------------------------------------------------------------------

struct TriggerMenu<Title: View>: View {
    let select: (InputTrigger) -> Void
    @ContentBuilder var label: () -> Title

    @Environment(Session.self) private var session
    @State private var control: UInt16?
    @State private var enteringControl = false
    @FocusState private var focused: Bool

    var body: some View {
        if enteringControl {
            HStack {
                TextField("Control number", value: $control, format: .number.grouping(.never)).focused($focused).onAppear { focused = true }
                Button("Cancel", systemImage: "xmark.circle") { enteringControl = false }.keyboardShortcut(.cancelAction)
                Button("Use control", systemImage: "checkmark.circle") {
                    switch control {
                    case let number?:
                        enteringControl = false
                        select(.control(number))
                    case nil: break
                    }
                }.disabled(control == nil).keyboardShortcut(.defaultAction)
            }.labelStyle(.iconOnly)
        } else {
            menu
        }
    }

    private var menu: some View {
        let last = session.input.lastInput?.trigger
        return Menu {
            if let last {
                Button("Last input · \(last.title)", systemImage: last.symbol) { select(last) }
                Divider()
            }
            Menu("Keyboard", systemImage: "keyboard") {
                choice(.anyKey)
                Button("HID usage") { select(InputTrigger(last?.usage ?? .keyboardOrKeypad(.keyboardSpacebar))) }
                Menu("Letters") { keys(from: .keyboardA, through: .keyboardZ) }
                Menu("Numbers") { keys(from: .keyboard1AndBang, through: .keyboard0AndRightBracket) }
                Menu("Function keys") {
                    keys(from: .keyboardF1, through: .keyboardF12)
                    keys(from: .keyboardF13, through: .keyboardF24)
                }
                Menu("Editing and navigation") {
                    keys(from: .keyboardReturnEnter, through: .keyboardCapsLock)
                    keys(from: .keyboardPrintScreen, through: .keyboardUpArrow)
                }
                Menu("Keypad") { keys(from: .keypadNumLockAndClear, through: .keypadPeriodAndDelete) }
                Menu("Modifiers") {
                    ForEach(Modifier.allCases, id: \.self) { modifier in
                        Button(modifier.rightUsage == nil ? modifier.symbol : "Left \(modifier.symbol)") { select(InputTrigger(modifier.usage)) }
                        if let right = modifier.rightUsage { Button("Right \(modifier.symbol)") { select(InputTrigger(right)) } }
                    }
                }
                Menu("Media keys") { ForEach(MediaKey.allCases, id: \.self) { key in choice(InputTrigger(key.usage)) } }
                Divider()
                Menu("Mac key codes") {
                    ForEach(Key.Special.allCases, id: \.self) { key in choice(.keyCode(key.codes.key)) }
                    Divider()
                    Button("Key number") { select(.keyCode(last?[case: \.keyCode] ?? Key.Special.space.codes.key)) }
                }
            }
            Menu("Mouse", systemImage: "computermouse") {
                choice(.movement)
                ForEach(InputAxis.allCases, id: \.self) { axis in choice(.wheel(axis)) }
                Divider()
                choice(.anyButton)
                ForEach(MouseButton.available, id: \.self) { button in choice(.button(button)) }
            }
            Menu("Gestures", systemImage: "hand.point.up.left") {
                choice(.stroke([]))
                ForEach(ContactGesture.allCases, id: \.self) { gesture in
                    if let counts = gesture.supportedCounts {
                        Menu(gesture.title.capitalized) { ForEach(counts, id: \.self) { fingers in choice(.gesture(gesture, fingers: fingers)) } }.disabled(counts.isEmpty)
                    } else {
                        Button(gesture.title.capitalized) { select(.gesture(gesture, fingers: max(session.input.context.fingers, 1))) }
                    }
                }
            }
            Menu("Device", systemImage: "dot.radiowaves.left.and.right") {
                ForEach(DeviceEvent.allCases, id: \.self) { event in choice(.device(event)) }
                Divider()
                ForEach(session.devices.all) { device in
                    let inputs = device.inputs.triggersByTitle
                    if !inputs.isEmpty { Menu(device.name) { ForEach(inputs, id: \.trigger) { trigger, title in Button(title) { select(trigger) } } } }
                }
                Divider()
                Menu("Mouse controls") {
                    let controls = Set(session.store.preferences.bindings.rows.lazy.flatMap(\.trigger.controls))
                    ForEach(controls.sorted(), id: \.self) { number in choice(.control(number)) }
                    Button("Control number…") {
                        control = last?[case: \.control]
                        enteringControl = true
                    }
                }
                Button("Axis number") { select(.axis(last?[case: \.axis] ?? HIDUsage.GenericDesktopUsage.x.rawValue)) }
            }
            Menu("Application", systemImage: "app") { ForEach(ApplicationEvent.allCases, id: \.self) { event in choice(.application(event)) } }
        } label: {
            label()
        }
    }

    private func choice(_ value: InputTrigger) -> some View { Button(value.title) { select(value) } }

    private func keys(from first: HIDUsage.KeyboardOrKeypadUsage, through last: HIDUsage.KeyboardOrKeypadUsage) -> some View {
        let keys = (first.rawValue...last.rawValue).compactMap(HIDUsage.KeyboardOrKeypadUsage.init(rawValue:))
        return ForEach(keys, id: \.self) { key in choice(InputTrigger(.keyboardOrKeypad(key))) }
    }
}

struct TriggerEditor: View {
    @Binding var row: InputBinding<ActionValue>

    @Environment(Session.self) private var session
    @State private var permitted = CGEventFlags()

    var body: some View {
        PanelSection {
            HStack {
                TriggerMenu { trigger in
                    row.replaceTrigger(with: trigger)
                } label: {
                    Label(row.title, systemImage: row.trigger.symbol).lineLimit(1)
                }
                RecordButton(target: .replace(row.id))
                Toggle("Enabled", isOn: $row.enabled).labelsHidden()
            }.panelRow()
            TriggerParameters(trigger: $row.trigger)
            compound
            DisclosureGroup("Options") {
                Picker("Stage", selection: $row.stage) {
                    Text("Substitution").tag(InputStage.substitution)
                    Text("Rule").tag(InputStage.rule)
                    Text("Function keys").tag(InputStage.function)
                }.help(row.stage.hint)
                Picker("Input", selection: $row.disposition) {
                    Text("Run actions").tag(InputDisposition.run)
                    Text("Pass through").tag(InputDisposition.pass)
                    Text("Block").tag(InputDisposition.consume)
                }
                Picker("Window", selection: $row.target) {
                    Text("Focused").tag(InputTarget.focused)
                    Text("Under pointer").tag(InputTarget.underPointer)
                }
                ModifierOptions(title: "Needs", flags: $row.required)
                Toggle(
                    "Allow any extra modifier",
                    isOn: Binding(
                        get: { row.allowed == nil },
                        set: { enabled in
                            permitted = row.allowed ?? permitted
                            row.allowed = enabled ? nil : permitted
                        }))
                if let allowed = Binding($row.allowed) { ModifierOptions(title: "Allows", flags: allowed) }
            }.panelRow()
            if row.trigger.leaves.contains(where: { $0.is(\.keyCode) }), !session.store.preferences.keyboard.keysWithoutDevice {
                Button {
                    session.navigation.show(.keyboards)
                    session.navigation.open()
                } label: {
                    Label("Turn on Keys with no device for Mac key codes", systemImage: "keyboard").foregroundStyle(.theme(.info))
                }.buttonStyle(.menuRow(dismissesPanel: false))
            }
            if let winner, winner.id != row.id {
                Button {
                    session.input.selectedRow = winner.id
                    session.navigation.present(.binding(winner.id))
                } label: {
                    Label("Currently matched by \(winner.title)", systemImage: "arrow.triangle.branch").foregroundStyle(.theme(.info))
                }.buttonStyle(.menuRow(dismissesPanel: false)).help("Show the binding that wins with these modifiers and the current input context")
            }
        }
    }

    private var winner: InputBinding<ActionValue>? {
        let input = session.input
        let observed = input.lastInput.flatMap { $0.trigger == row.trigger ? $0 : nil }
        let edge: InputEdge? =
            switch row.trigger {
            case _ where !row.enabled || row.disposition == .run && row.outputs.isEmpty: nil
            case .chord, .sequence: nil
            case .movement, .wheel, .axis: observed?.edge
            case .application, .device, .stroke, .gesture(.tap, _): .pulse
            default: .down
            }
        return edge.flatMap { edge in
            input.router.binding(
                for: NormalizedInput(
                    trigger: row.trigger, edge: edge, timestamp: .inputTime, device: observed?.device ?? input.context.device, modifiers: row.required, delta: observed?.delta ?? .zero))
        }
    }

    @ContentBuilder private var compound: some View {
        let trigger = $row.trigger
        switch trigger[case: \.sequence] ?? trigger[case: \.chord] {
        case let members?:
            VStack(alignment: .leading) {
                Picker("Combine", selection: $row.isChord) {
                    Text("Chord").tag(true)
                    Text("Sequence").tag(false)
                }.pickerStyle(.segmented)
                InputMembers(values: members, collapse: { row.replaceTrigger(with: $0) }) { member in
                    VStack(alignment: .leading) {
                        HStack {
                            TriggerMenu { replacement in
                                member.wrappedValue = replacement
                            } label: {
                                Text(member.wrappedValue.title).lineLimit(1)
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
                    Label("Add input", systemImage: "plus")
                }
                if case .chord = row.trigger {
                    let options = $row.chordOptions[dynamicMember: \.[omitting: ChordOptions()]]
                    order("Press order", selection: options.pressOrder)
                    order("Release order", selection: options.releaseOrder)
                    Picker("End on", selection: options.endsOn) {
                        Text("First release").tag(ChordOptions.Release.first)
                        Text("Last release").tag(ChordOptions.Release.last)
                    }
                    Toggle("Allow other inputs between presses", isOn: options.allowsInterruption)
                }
            }.panelRow(.detail)
        case nil:
            HStack {
                TriggerMenu { input in
                    row.replaceTrigger(with: .chord([row.trigger, input]))
                } label: {
                    Text("Chord with")
                }
                TriggerMenu { input in
                    row.replaceTrigger(with: .sequence([row.trigger, input]))
                } label: {
                    Text("Followed by")
                }
            }.panelRow(.detail)
        }
    }

    private func order(_ title: LocalizedStringResource, selection: Binding<ChordOptions.Order>) -> some View {
        Picker(title, selection: selection) {
            Text("Any").tag(ChordOptions.Order.any)
            Text("As listed").tag(ChordOptions.Order.forward)
            Text("Reverse").tag(ChordOptions.Order.reverse)
        }
    }
}

private struct TriggerParameters: View {
    @Binding var trigger: InputTrigger

    var body: some View {
        if let gesture = $trigger[case: \.gesture] {
            let (kind, fingers) = gesture.wrappedValue
            if let counts = kind.supportedCounts {
                Picker("Fingers", selection: gesture.fingers) {
                    ForEach(counts, id: \.self) { count in Text(count, format: .number).tag(count) }
                    if !counts.contains(fingers) { Text("\(fingers) · Unavailable").tag(fingers) }
                }.panelRow(.detail)
            } else {
                Stepper("Fingers \(fingers)", value: gesture.fingers, in: 1...Int.max).panelRow(.detail)
            }
        } else if let key = $trigger[case: \.key] {
            HStack {
                TextField("Usage page", value: key.page, format: .number.grouping(.never))
                TextField("Usage", value: key.usage, format: .number.grouping(.never))
            }.panelRow(.detail)
        } else if let number = $trigger[case: \.control] ?? $trigger[case: \.axis] ?? $trigger[case: \.keyCode] {
            TextField("Number", value: number, format: .number.grouping(.never)).panelRow(.detail)
        } else if let path = $trigger[case: \.stroke] {
            StrokeEditor(points: path).panelRow(.detail)
        }
    }
}

private struct StrokeEditor: View {
    @Binding var points: [SIMD2<Double>]
    @Environment(\.theme) private var theme
    @GestureState private var drawing: [CGPoint] = []

    var body: some View {
        let spacing = theme.spacing
        let samples = drawing.isEmpty ? points.map { CGPoint(x: $0.x, y: $0.y) } : drawing
        let path = Path { $0.addLines(samples) }
        let shape = theme.surfaceShape(.control)
        shape.fill(.theme(.hover)).overlay {
            if let first = samples.first {
                GeometryReader { geometry in
                    let fit = drawing.isEmpty ? transform(path.boundingRect, in: geometry.size, inset: spacing.md) : CGAffineTransform.identity
                    path.applying(fit).stroke(.theme(.accent), style: StrokeStyle(lineWidth: spacing.xxs, lineCap: .round, lineJoin: .round))
                    Circle().fill(.theme(.accent)).frame(width: spacing.md, height: spacing.md).position(first.applying(fit))
                }
            } else {
                Label("Draw the trigger here", systemImage: "scribble").foregroundStyle(.theme(.secondary))
            }
        }.aspectRatio(2, contentMode: .fit).clipShape(shape).contentShape(shape).gesture(
            DragGesture().updating($drawing) { value, draft, _ in draft.append(contentsOf: draft.isEmpty ? [value.startLocation, value.location] : [value.location]) }.onEnded { value in
                let draft = drawing.isEmpty ? [value.startLocation] : drawing
                let tail = draft.last == value.location ? [] : [value.location]
                points = chain(draft, tail).map { SIMD2(Double($0.x), Double($0.y)) }
            }
        ).accessibilityLabel("Drawn stroke").help("Drag to replace the stroke. The dot marks its start. Perform the stroke with a button that passes through.")
    }

    private func transform(_ bounds: CGRect, in size: CGSize, inset: CGFloat) -> CGAffineTransform {
        let area = CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
        let fit = min(1, area.width / max(bounds.width, 1), area.height / max(bounds.height, 1))
        return CGAffineTransform(translationX: area.midX, y: area.midY).scaledBy(x: fit, y: fit).translatedBy(x: -bounds.midX, y: -bounds.midY)
    }
}

private struct ModifierOptions: View {
    let title: LocalizedStringResource
    @Binding var flags: CGEventFlags

    var body: some View {
        DisclosureGroup {
            Toggle("⇪ Caps Lock", isOn: selected(.maskAlphaShift))
            ForEach(Modifier.allCases, id: \.self) { modifier in
                let name = "\(modifier.symbol) \(modifier.rawValue.localizedCapitalized)"
                if let right = modifier.rightKey {
                    let sides = modifier.key.flag.union(right.flag)
                    let side = Binding(get: { flags.intersection(sides).rawValue }, set: { value in flags = flags.subtracting(sides).union(CGEventFlags(rawValue: value)) })
                    Picker(name, selection: side) {
                        Text("Off").tag(UInt64.zero)
                        Text("Either").tag(modifier.flag.rawValue)
                        Text("Left").tag(modifier.key.flag.rawValue)
                        Text("Right").tag(right.flag.rawValue)
                        Text("Both").tag(sides.rawValue)
                    }.pickerStyle(.segmented)
                } else {
                    Toggle(name, isOn: selected(modifier.flag))
                }
            }
        } label: {
            let symbols = flags.bindingSymbols
            LabeledContent {
                Text(symbols.isEmpty ? "None" : symbols)
            } label: {
                Text(title)
            }
        }
    }

    private func selected(_ flag: CGEventFlags) -> Binding<Bool> { Binding(get: { flags.contains(flag) }, set: { flags = $0 ? flags.union(flag) : flags.subtracting(flag) }) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ContactGesture {
    fileprivate var supportedCounts: [Int]? {
        switch self {
        case .tap, .click, .force, .rest: nil
        case .swipeLeft, .swipeRight, .swipeUp, .swipeDown, .pinchIn, .pinchOut, .clockwise, .counterclockwise: TouchRecognizer.Configuration().supportedFingerCounts.sorted()
        }
    }
}

extension Sequence<InputTrigger> {
    @MainActor var triggersByTitle: [(trigger: InputTrigger, title: String)] { map { (trigger: $0, title: $0.title) }.sorted(using: KeyPathComparator(\.title, comparator: .localizedStandard)) }
}

extension Device {
    @MainActor fileprivate var inputs: some Sequence<InputTrigger> {
        usages.values.compactMap { usage -> InputTrigger? in
            switch (kind, usage) {
            case (.controller, .genericDesktop(let axis?)): .axis(axis.rawValue)
            case (_, .genericDesktop(.x)), (_, .genericDesktop(.y)): .movement
            case (_, .genericDesktop(.wheel)): .wheel(.vertical)
            case (_, .consumer(.acPan)): .wheel(.horizontal)
            case (_, .keyboardOrKeypad(.some)), (_, .consumer(.some)): InputTrigger(usage)
            default: nil
            }
        }.uniqued()
    }
}

extension InputBinding {
    mutating func replaceTrigger(with value: InputTrigger) {
        trigger = value
        chordOptions = nil
    }

    fileprivate var isChord: Bool {
        get { trigger.is(\.chord) }
        set {
            switch trigger {
            case .chord(let members) where !newValue: replaceTrigger(with: .sequence(members))
            case .sequence(let members) where newValue: replaceTrigger(with: .chord(members))
            default: break
            }
        }
    }
}
