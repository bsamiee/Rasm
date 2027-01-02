internal import CasePaths
internal import Foundation
internal import Interface
internal import WindowControl

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable nonisolated enum SlotContent: RadialMenuEntry {
    struct Value: Codable, Equatable, Sendable {
        var target: ActionValue.Level
        var range = ActionValue.Level.scale.range
        var step = ActionValue.Level.scale.increment
        var acceptsOnClick = false

        var scale: NumericScale { NumericScale(in: range, step: step).restricted(to: ActionValue.Level.scale.range) }
    }

    case empty
    case action(ActionValue)
    case value(Value)
    case submenu(String, [RadialMenuSlot<Self>])

    var label: (title: String, symbol: String) {
        switch self {
        case .empty: (String(localized: "Add slot"), Theme.system.radialMenu.addSymbol.name)
        case .action(let action): (String(localized: action.descriptor.title), action.descriptor.symbol)
        case .value(let value): (String(localized: value.target.kind.title), value.target.kind.symbol)
        case .submenu(let name, _): (name, ActionCatalog.Item.submenu.label.symbol)
        }
    }

    var children: [RadialMenuSlot<Self>]? {
        get { self[case: \.submenu]?.1 }
        set { self = self[case: \.submenu].map { name, _ in .submenu(name, newValue ?? []) } ?? self }
    }

    static let defaults: [Self] = [
        .action(.system(.missionControl)), .action(.system(.expose)), .action(.system(.screenshot)), .action(.muteInput), .value(.init(target: .volume)), .value(.init(target: .brightness)),
        .submenu(String(localized: "Spaces"), [.init(content: .action(.window(.space(.previous)))), .init(content: .action(.window(.space(.next))))]), .empty
    ]
}
