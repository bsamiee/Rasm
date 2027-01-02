internal import Algorithms
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
public import Desktop
internal import Foundation
internal import Interface
internal import OrderedCollections
public import SwiftUI
internal import Tagged
internal import WindowServer

// --- [COMMANDS] ------------------------------------------------------------------------

public struct WindowCommandField: View {
    @Binding private var command: WindowCommand
    @Binding private var target: WindowTarget?
    private let controller: WindowController

    public init(command: Binding<WindowCommand>, target: Binding<WindowTarget?>, controller: WindowController) { (_command, _target, self.controller) = (command, target, controller) }

    public var body: some View {
        let descriptor = command.descriptor
        let options = descriptor.choices
        options.dropFirst().first.map { _ in
            Picker(selection: $command) {
                ForEach(options, id: \.command) { choice in Text(choice.title).tag(choice.command) }
            } label: {
                Text("Window", bundle: .module)
            }.onChange(of: descriptor.targeting) { _, mode in target = mode?.retaining(target) }
        }
        Binding<Int>($command.index).map { index in
            Stepper(value: index, in: 1...Int.max) {
                LabeledContent {
                    Text(index.wrappedValue, format: .number)
                } label: {
                    Text(descriptor.indexTitle)
                }
            }
        }
        $command[case: \.place].map { GridPlacementField(placement: $0, controller: controller) }
        descriptor.targeting.map { WindowTargetField(target: $target, mode: $0, controller: controller) }
    }
}

public struct WindowPlacementField: View {
    @Binding private var placement: WindowCommand.Placement?
    private let grid: GridCell
    private let controller: WindowController

    public init(placement: Binding<WindowCommand.Placement?>, grid: GridCell, controller: WindowController) { (_placement, self.grid, self.controller) = (placement, grid, controller) }

    public var body: some View {
        Picker(selection: $placement) {
            Text("Leave in place", bundle: .module).tag(WindowCommand.Placement?.none)
            ForEach((placement ?? .grid(grid)).choices(in: grid), id: \.self) { choice in Text(WindowCommand.place(choice).descriptor.title).tag(choice) }
        } label: {
            Text("Place window", bundle: .module)
        }
        Binding($placement).map { GridPlacementField(placement: $0, controller: controller) }
    }
}

// --- [PLACEMENT] -----------------------------------------------------------------------

private struct GridPlacementField: View {
    @Binding var placement: WindowCommand.Placement
    let controller: WindowController
    @State private var displays: [Display] = []

    var body: some View {
        $placement[case: \.grid].map { grid in
            Group {
                GridSpanPicker(selection: grid.0).task(id: ObjectIdentifier(controller)) { await controller.snapshots().map { $0.displays }.removeDuplicates().forEach { displays = $0 } }
                insets(.init("Margins", bundle: .module), grid.margins)
                insets(.init("Gaps", bundle: .module), grid.gaps)
                let names = OrderedDictionary(
                    displays.map { display in
                        let id = display.uuid
                        return (id, display.name ?? id.uuidString)
                    }, uniquingKeysWith: { first, _ in first })
                ForEach(names.keys.union(grid.displays.wrappedValue.keys), id: \.self) { id in
                    let override = grid.displays[dynamicMember: \.[id]]
                    Toggle(isOn: override.isPresent(or: grid.0.wrappedValue)) { Text(verbatim: names[id] ?? id.uuidString) }
                    Binding(override).map { GridSpanPicker(selection: $0) }
                }
            }
        }
    }

    @ContentBuilder private func insets(_ title: LocalizedStringResource, _ value: Binding<PaddingInsets?>) -> some View {
        Toggle(isOn: value.isPresent(or: .zero)) { Text(title) }
        Binding(value).map { edges in
            Grid {
                GridRow {
                    TextField(value: edges.left, format: .number) { Text("Left", bundle: .module) }
                    TextField(value: edges.right, format: .number) { Text("Right", bundle: .module) }
                }
                GridRow {
                    TextField(value: edges.top, format: .number) { Text("Top", bundle: .module) }
                    TextField(value: edges.bottom, format: .number) { Text("Bottom", bundle: .module) }
                }
            }
        }
    }
}

// --- [TARGETS] -------------------------------------------------------------------------

private struct WindowTargetField: View {
    @Binding var target: WindowTarget?
    let mode: WindowCommand.Targeting
    let controller: WindowController
    @State private var windows: [WindowSnapshot] = []

    var body: some View {
        Menu {
            choose(nil)
            switch mode {
            case .lead: single
            case .window, .application:
                single
                selection
            case .arrangement: selection
            }
        } label: {
            LabeledContent {
                title(for: target)
            } label: {
                Text("Target", bundle: .module)
            }
        }.task(id: ObjectIdentifier(controller)) { await controller.snapshots().map { $0.windows }.removeDuplicates().forEach { windows = $0 } }
        Binding<CGPoint?>($target[case: \.underCursor]).map { point in
            Group {
                Toggle(isOn: point.isPresent(or: .zero)) { Text("At point", bundle: .module) }
                Binding(point).map { point in
                    HStack {
                        TextField(value: point.x.real, format: .number) { Text("X", bundle: .module) }
                        TextField(value: point.y.real, format: .number) { Text("Y", bundle: .module) }
                    }
                }
            }
        }
    }

    private func choose(_ value: WindowTarget?) -> some View {
        Button {
            target = value
        } label: {
            title(for: value)
        }
    }

    @ContentBuilder private func title(for target: WindowTarget?) -> some View {
        switch target {
        case nil: Text(mode.inheritedTitle)
        case .focused: Text("Focused window", bundle: .module)
        case .frontmost: Text("Frontmost window", bundle: .module)
        case .underCursor: Text("Window under pointer", bundle: .module)
        case .application(let bundleID): ApplicationLabel(bundleID: bundleID)
        case .window(let id): Text(verbatim: windows.first { $0.id == id }?.displayTitle ?? id.rawValue.description)
        case .instance(let id): Text(verbatim: windows.first { $0.instance == id }?.displayTitle ?? id.uuidString)
        case .windows(let ids): Text("\(ids.count) selected windows", bundle: .module)
        }
    }

    @ContentBuilder private var single: some View {
        choose(.focused)
        choose(.frontmost)
        choose(.underCursor())
        menu(.init("Application", bundle: .module), windows.uniqued(on: \.bundleID), label: \.appName) { .application(bundleID: $0.bundleID) }
        menu(.init("Window ID", bundle: .module), windows, label: \.displayTitle) { .window(id: $0.id) }
        menu(.init("Window instance", bundle: .module), windows, label: \.displayTitle) { $0.instance.map(WindowTarget.instance) }
    }

    private func menu(_ title: LocalizedStringResource, _ candidates: [WindowSnapshot], label: KeyPath<WindowSnapshot, String>, value: (WindowSnapshot) -> WindowTarget?) -> some View {
        let rows = candidates.compactMap { window in value(window).map { (window.id, window[keyPath: label], $0) } }
        return Menu(title) {
            ForEach(rows, id: \.0) { _, name, value in
                Button {
                    target = value
                } label: {
                    Text(verbatim: name)
                }
            }
        }
    }

    private var selection: some View {
        Section {
            let names = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0.displayTitle) })
            ForEach((target?[case: \.windows] ?? []).union(windows.map(\.id)), id: \.self) { id in
                Toggle(isOn: $target[dynamicMember: \.[selected: id]]) { Text(verbatim: names[id] ?? id.rawValue.description) }
            }
        } header: {
            Text("Selected windows", bundle: .module)
        }
    }
}

extension Optional where Wrapped == WindowTarget {
    fileprivate subscript(selected id: WindowSnapshot.ID) -> Bool {
        get { self?[case: \.windows]?.contains(id) == true }
        set {
            let selected = self?[case: \.windows] ?? []
            let ids = newValue ? selected.union([id]) : selected.subtracting([id])
            self = ids.first.map { _ in .windows(ids: ids) }
        }
    }
}
