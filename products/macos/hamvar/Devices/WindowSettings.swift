internal import Desktop
internal import Encoding
internal import Foundation
internal import Interface
internal import Pointer
internal import SwiftUI
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable nonisolated struct WindowSettings: Equatable, Sendable {
    enum Layout: String, CaseIterable, Codable, Sendable {
        case halves
        case thirds
        case quarters
        case grid

        var title: LocalizedStringResource {
            switch self {
            case .halves: "Halves"
            case .thirds: "Thirds"
            case .quarters: "Quarters"
            case .grid: "Grid"
            }
        }
    }

    var focusFollowsPointer = false
    var clickThrough = false
    var scrollToRaise = false
    var layout = Layout.halves
    var gap: Double = 8
    var columns: UInt8 = 3
    var rows: UInt8 = 3

    func apply(to settings: inout WindowControl::WindowSettings) {
        let (width, height): (Int, Int) =
            switch layout {
            case .halves: (2, 1)
            case .thirds: (3, 1)
            case .quarters: (2, 2)
            case .grid: (Int(columns), Int(rows))
            }
        var (policy, input) = (settings.policy, settings.input)
        policy.gestureBindings = [:]
        policy.hoverFocus = focusFollowsPointer ? HoverFocusPolicy() : nil
        policy.padding.windowGap = gap
        var drag = input.eventTap.drag ?? .default
        drag.snapMode = .areas(EdgeSnap.Area.grid(columns: width, rows: height))
        input.eventTap.drag = drag
        input.eventTap.clickThrough = clickThrough ? [.left] : []
        input.eventTap.scrollToRaise = scrollToRaise
        (settings.policy, settings.input) = (policy, input)
    }
}

struct WindowOptions: View {
    @Edited private var settings: WindowSettings

    init(store: SettingsStore) {
        @Bindable var model = store
        _settings = Edited($model.preferences.windows, onEditingChanged: store.editingChanged)
    }

    var body: some View {
        let selection = $settings.binding
        PanelSection {
            Toggle("Focus follows the pointer", isOn: selection.focusFollowsPointer).help("Focus the window under the pointer without raising it").panelRow()
            Toggle("Click through", isOn: selection.clickThrough).help("Act on a background window with the first click").panelRow()
            Toggle("Scroll to raise", isOn: selection.scrollToRaise).help("Raise a background window when scrolling over it").panelRow()
        }
        PanelSection {
            Picker("Snap layout", selection: selection.layout) { ForEach(WindowSettings.Layout.allCases, id: \.self) { layout in Text(layout.title) } }.pickerStyle(.menu).help(
                "Drag a window to a display edge to snap it into the nearest edge cell"
            ).panelRow()
            if settings.layout == .grid {
                dimension("Columns", \.columns)
                dimension("Rows", \.rows)
            }
            let gap = $settings.part(\.gap)
            ValueSlider("Gap", value: gap, scale: NumericScale(in: 0...24, step: 2), unit: Text("pt")).reset("Reset gap") { gap.set(WindowSettings().gap) }.help("Space between snapped windows")
                .panelRow()
        }.editCommit(.atEnd).undoable(nil)
    }

    private func dimension(_ title: LocalizedStringResource, _ field: WritableKeyPath<WindowSettings, UInt8>) -> some View {
        let count = $settings.part(field).map(Double.init, { next, current in UInt8(exactly: next) ?? current })
        return LabeledContent(title) {
            HStack {
                NumberField(title, value: count, scale: NumericScale(in: 1...Double(UInt8.max), step: 1))
                Stepper(title, value: $settings.binding[dynamicMember: field], in: 1 ... .max).labelsHidden()
            }
        }.panelRow()
    }
}
