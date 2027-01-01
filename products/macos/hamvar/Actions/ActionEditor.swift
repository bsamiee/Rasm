internal import CasePaths
internal import Desktop
internal import Encoding
internal import Foundation
internal import IdentifiedCollections
internal import InputMapping
internal import Interface
internal import Keyboard
internal import Pointer
internal import Processes
internal import SwiftUI
internal import Tagged
internal import UniformTypeIdentifiers
internal import WindowControl

private import struct Subprocess.Configuration

// --- [TYPES] ---------------------------------------------------------------------------

struct ActionEditor: View {
    @Binding var action: ActionValue
    var excluding: Set<UUID> = []
    @Environment(Session.self) private var session
    @State private var importing = false
    @State private var gridWidth: CGFloat = 0
    @Environment(\.theme.spacing) private var spacing

    var body: some View {
        switch action {
        case .key(let chord): ShortcutRecorder("Keystroke", shortcut: Binding(get: { chord }, set: { action = .key($0 ?? chord) }), requiresPrimaryModifier: false)
        case .usage:
            if let codes = $action[case: \.usage] {
                HStack {
                    TextField("Page", value: codes.page, format: .number)
                    TextField("Usage", value: codes.usage, format: .number)
                }
            }
        case .modifiers, .sticky:
            if let modifiers = $action[case: \.modifiers] ?? $action[case: \.sticky] {
                HStack { ForEach(Modifier.allCases, id: \.self) { flag in Toggle(flag.symbol, isOn: modifiers[dynamicMember: \.[contains: flag]]) } }.toggleStyle(.button)
            }
        case .capsLockLED: $action[case: \.capsLockLED].map { Toggle("On", isOn: $0) }
        case .shortcut, .transformSelection: if let name = $action[case: \.shortcut] ?? $action[case: \.transformSelection] { ShortcutField(name: name) }
        case .text, .message, .command: if let text { TextField(action.kind.title, text: text, axis: .vertical).lineLimit(1...5) }
        case .application:
            if let app = $action[case: \.application] {
                ApplicationPicker(selection: Binding(get: { app.0.wrappedValue.isEmpty ? nil : app.0.wrappedValue }, set: { app.0.wrappedValue = $0 ?? "" }))
                Picker("Place window", selection: app.placement) {
                    Text("Leave in place").tag(WindowCommand.Placement?.none)
                    ForEach(PlacementPreset.catalog) { entry in Text(entry.title).tag(WindowCommand.Placement.frame(by: entry.preset.action)) }
                }
            }
        case .url: if let url = $action[case: \.url] { TextField("URL", value: url, format: .url) }
        case .file(let url):
            Button(url.lastPathComponent, systemImage: "folder") { importing = true }.fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
                do { action = .file(try result.get()) } catch CocoaError.userCancelled { return } catch { session.report(error) }
            }
        case .click:
            if let click = $action[case: \.click] {
                HStack {
                    Picker("Button", selection: click.0) { ForEach(MouseButton.available, id: \.self) { button in Text(InputTrigger.button(button).title).tag(button) } }
                    Stepper("Clicks \(click.count.wrappedValue)", value: click.count, in: 1...Int.max)
                }
            }
        case .move, .scroll:
            if let delta = $action[case: \.move] ?? $action[case: \.scroll] {
                HStack {
                    TextField("Horizontal", value: delta.x, format: .number)
                    TextField("Vertical", value: delta.y, format: .number)
                }
            }
        case .window(let command): window(command)
        case .inputSource:
            if let source = $action[case: \.inputSource] {
                let sources = KeyboardLayout.InputSource.selectable.map { Identified($0, id: \.id) }
                SearchPicker("Source", sources, selection: source, prompt: "Unavailable input source") { item in
                    PickerOption(item.value.localizedName ?? item.id, keywords: item.value.languages + [item.id])
                }
            }
        case .level: if let level = $action[case: \.level] { ValueSlider("\(level.wrappedValue.0.title)", value: level.1, scale: ActionValue.Level.scale, unit: Text("%")) }
        case .sequence:
            if let id = $action[case: \.sequence] {
                let macros = session.store.preferences.macros.entries.elements.filter { !excluding.contains($0.id) }
                SearchPicker("Macro", macros, selection: id, prompt: "Unavailable macro") { PickerOption($0.known.name) }
            }
        case .variable:
            if let assignment = $action[case: \.variable] {
                HStack {
                    TextField("Variable", text: assignment.0).textInputSuggestions(session.input.context.variables.keys.sorted(), id: \.self) { variable in Text(variable).textInputCompletion(variable)
                    }
                    TextField("Value", value: assignment.1, format: .number)
                }
            }
        case .connect, .disconnect:
            if let id = $action[case: \.connect] ?? $action[case: \.disconnect] {
                Picker("Device", selection: id) {
                    let devices = session.devices.all.filter { $0.canToggleConnection || $0.id.rawValue == id.wrappedValue }
                    if !devices.contains(where: { $0.id.rawValue == id.wrappedValue }) { Text("Missing device").tag(id.wrappedValue) }
                    ForEach(devices) { device in Text(device.name).tag(device.id.rawValue) }
                }
            }
        case .configuration:
            if let name = $action[case: \.configuration] {
                let choices = session.store.configurations.map { Identified($0, id: $0.deletingPathExtension().lastPathComponent) }
                SearchPicker("Configuration", choices, selection: name, prompt: "Missing configuration") { PickerOption($0.id) }
            }
        case .system, .muteInput, .ring, .panel, .status: EmptyView()
        }
    }

    private var text: Binding<String>? {
        switch action {
        case .text: $action[case: \.text]
        case .message: $action[case: \.message]
        case .command: $action[case: \.command]
        default: nil
        }
    }

    @ViewBuilder private func window(_ command: WindowCommand) -> some View {
        switch command {
        case .place(.grid(let cell)):
            if let grid = Binding($action.grid) {
                let columns = max(cell.columns, 1)
                let rows = max(cell.rows, 1)
                VStack {
                    if CGFloat(max(columns, rows)) * (spacing.lg + spacing.item) <= gridWidth {
                        GridPicker("Grid cell", selection: grid.origin, columns: columns) {
                            ForEach(0..<(columns * rows), id: \.self) { index in
                                let point = SIMD2(index % columns, index / columns)
                                let center = CGPoint(x: (Double(point.x) + 0.5) / Double(columns), y: (Double(point.y) + 0.5) / Double(rows))
                                Rectangle().fill(.primary.opacity(cell.region.contains(center) ? 0.7 : 0.1)).frame(height: spacing.lg).accessibilityLabel("Row \(point.y + 1), column \(point.x + 1)")
                                    .tag(point)
                            }
                        }
                    } else {
                        HStack {
                            Stepper("Column \(cell.column + 1)", value: grid.origin.x, in: 0...(columns - 1))
                            Stepper("Row \(cell.row + 1)", value: grid.origin.y, in: 0...(rows - 1))
                        }
                    }
                    HStack {
                        Stepper("Columns \(cell.columnSpan)", value: grid.columnSpan, in: 1...max(1, columns - max(0, cell.column)))
                        Stepper("Rows \(cell.rowSpan)", value: grid.rowSpan, in: 1...max(1, rows - max(0, cell.row)))
                    }
                }.frame(maxWidth: .infinity).onGeometryChange(for: CGFloat.self, of: \.size.width) { gridWidth = $0 }
            }
        case .space, .moveToSpace, .display:
            Picker("Destination", selection: $action) {
                ForEach(ActionValue.commands.filter { $0.kind.id == action.kind.id }, id: \.self) { item in Text(item.title).tag(item) }
                Text("By number").tag(ActionValue.window(command.at(slot: action.slot ?? 1)))
            }
            if let slot = Binding($action.slot) { Stepper("Number \(slot.wrappedValue)", value: slot, in: 1...Int.max) }
        default: Picker("Window", selection: $action) { ForEach(ActionValue.commands.filter { $0.kind.group == .windows }, id: \.self) { item in Text(item.title).tag(item) } }
        }
    }
}

struct ShortcutField: View {
    @Binding var name: String
    @Environment(Session.self) private var session
    @State private var choices: [String] = []

    var body: some View {
        TextField("Shortcut", text: $name).textInputSuggestions(choices, id: \.self) { choice in Text(choice).textInputCompletion(choice) }.task {
            do {
                let output = try await session.shortcuts(["list"]).output()
                choices = output.split(whereSeparator: \.isNewline).map(String.init)
            } catch where Task.isCancelled { return } catch { session.report(error) }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionValue {
    fileprivate var slot: Int? {
        get {
            switch self {
            case .window(.display(.index(let number))), .window(.space(.index(let number))), .window(.moveToSpace(.index(let number))): number
            default: nil
            }
        }
        set {
            switch (self, newValue) {
            case (.window(let command), let number?): self = .window(command.at(slot: number))
            default: break
            }
        }
    }

    fileprivate var grid: GridCell? {
        get {
            switch self {
            case .window(.place(.grid(let cell))): cell
            default: nil
            }
        }
        set { self = newValue.map { .window(.place(.grid($0))) } ?? self }
    }
}

nonisolated extension WindowCommand {
    fileprivate func at(slot: Int) -> Self {
        switch self {
        case .display: .display(.index(slot: slot))
        case .space: .space(.index(slot: slot))
        case .moveToSpace: .moveToSpace(.index(slot: slot))
        default: self
        }
    }
}

nonisolated extension GridCell {
    fileprivate var origin: SIMD2<Int> {
        get { SIMD2(column, row) }
        set {
            (column, row) = (newValue.x, newValue.y)
            columnSpan = min(columnSpan, columns - column)
            rowSpan = min(rowSpan, rows - row)
        }
    }
}
