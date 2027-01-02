internal import Desktop
internal import Encoding
internal import Files
internal import Foundation
internal import Interface
internal import SwiftUI
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable nonisolated struct WindowSettings: Equatable, Sendable {
    enum Layout: String, CaseIterable, Codable, Sendable {
        case halves
        case thirds
        case quarters
        case grid

        var definition: (title: LocalizedStringResource, cells: (columns: Int, rows: Int)?) {
            switch self {
            case .halves: ("Halves", (2, 1))
            case .thirds: ("Thirds", (3, 1))
            case .quarters: ("Quarters", (2, 2))
            case .grid: ("Grid", nil)
            }
        }
    }

    static let standard = Self()
    static let gaps = NumericScale(in: 0...24, step: 2)
    static let counts = NumericScale(in: 1...Double(UInt8.max), step: 1)

    var focusFollowsPointer = false
    var clickThrough = false
    var scrollToRaise = false
    var layout = Layout.halves
    var gap: Double = 8
    var columns: UInt8 = 3
    var rows: UInt8 = 3

    func apply(to settings: inout WindowControl::WindowSettings) {
        let cells = layout.definition.cells ?? (Int(columns), Int(rows))
        settings.policy.gestureBindings = [:]
        settings.policy.hoverFocus = focusFollowsPointer ? HoverFocusPolicy() : nil
        settings.policy.padding.windowGap = CGSize(width: gap, height: gap)
        var drag = settings.input.eventTap.drag ?? .default
        drag.snapMode = .areas(EdgeSnap.Area.grid(columns: cells.columns, rows: cells.rows))
        settings.input.eventTap.drag = drag
        settings.input.eventTap.clickThrough = clickThrough ? [.left] : []
        settings.input.eventTap.scrollToRaise = scrollToRaise
    }
}

struct WindowOptions: View {
    @Environment(\.theme.menu.row) private var row
    @Edited private var settings: WindowSettings

    init(store: DocumentModel<Preferences>) {
        @Bindable var model = store
        _settings = Edited($model.windows, onEditingChanged: store.editing)
    }

    var body: some View {
        let selection = $settings.binding
        let gap = $settings.part(\.gap)
        PanelSection(rows: row) {
            Toggle("Focus follows the pointer", isOn: selection.focusFollowsPointer).help("Focus the window under the pointer without raising it")
            Toggle("Click through", isOn: selection.clickThrough).help("Act on a background window with the first click")
            Toggle("Scroll to raise", isOn: selection.scrollToRaise).help("Raise a background window when scrolling over it")
        }
        PanelSection(rows: row) {
            Picker("Snap layout", selection: selection.layout) { ForEach(WindowSettings.Layout.allCases, id: \.self) { layout in Text(layout.definition.title) } }.pickerStyle(.menu).help(
                "Drag a window to a display edge to snap it into the nearest edge cell")
            settings.layout == .grid
                ? Group {
                    count("Columns", \.columns)
                    count("Rows", \.rows)
                } : nil
            ValueSlider("Gap", selection: .value(gap), scale: WindowSettings.gaps, unit: Text("pt"), reset: (Text("Reset gap"), { gap.set(WindowSettings.standard.gap) })).help(
                "Space between snapped windows")
        }.editCommit(.atEnd).undoable(nil)
    }

    private func count(_ title: LocalizedStringResource, _ field: WritableKeyPath<WindowSettings, UInt8>) -> some View {
        let value = $settings.part(field).map(Double.init, { next, current in UInt8(exactly: next) ?? current })
        return LabeledContent {
            NumberField(title, value: value, scale: WindowSettings.counts, showsStepper: true)
        } label: {
            Text(title)
        }
    }
}
