internal import CoreGraphics
internal import CoreHID
internal import Foundation
internal import HamvarKeyboardProtocol
internal import InputMapping
internal import Keyboard
internal import OrderedCollections
internal import Pointer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputBinding {
    @MainActor var title: String { required.bindingSymbols + trigger.title }
    @MainActor func title(in rule: InputRule<Action>) -> String { rule.name.isEmpty ? title : "\(rule.name) · \(title)" }
    var outputsByPhase: OrderedDictionary<InputPhase, [InputOutput<Action>]> { OrderedDictionary(grouping: outputs, by: \.phase) }
}

extension InputTrigger {
    @MainActor var title: String {
        switch self {
        case .key(let page, let code): HIDUsage(page: page, usage: code).keyTitle
        case .keyCode(let code): Key.Special.byCode[code]?.rawValue.localizedCapitalized ?? KeyboardLayout.current()?.legend(for: code) ?? "Key \(code)"
        case .anyKey: "Any key"
        case .button(let button):
            switch button {
            case .left: "Primary button"
            case .right: "Secondary button"
            case .center: "Middle button"
            default: "Button \(button.rawValue + 1)"
            }
        case .anyButton: "Any button"
        case .control(let id): "Control \(id)"
        case .movement: "Pointer motion"
        case .wheel(.horizontal): "Side scroll"
        case .wheel(.vertical): "Wheel"
        case .wheel(.thumb): "Thumb wheel"
        case .gesture(let gesture, let fingers): "\(fingers)-finger \(gesture.title)"
        case .axis(let id): HIDUsage.GenericDesktopUsage(rawValue: id).map { HIDUsage.genericDesktop($0).keyTitle } ?? "Axis \(id)"
        case .application(.opened): "Application opened"
        case .application(.closed): "Application closed"
        case .application(.frontmost): "Application activated"
        case .device(.connected): "Device connected"
        case .device(.disconnected): "Device disconnected"
        case .device(.nearby): "Device nearby"
        case .device(.worn): "Worn"
        case .device(.removed): "Removed"
        case .device(.lowBattery): "Low battery"
        case .device(.hostChanged): "Host changed"
        case .device(.modeChanged): "Mode changed"
        case .chord(let keys): keys.map(\.title).joined(separator: " + ")
        case .sequence(let keys): keys.map(\.title).joined(separator: " → ")
        case .stroke(let points): points.isEmpty ? "Draw a stroke" : "Drawn stroke"
        }
    }

    var symbol: String {
        switch self {
        case .key, .keyCode, .anyKey: "keyboard"
        case .button, .anyButton, .control: "computermouse"
        case .movement: "cursorarrow.motionlines"
        case .wheel: "dial.medium"
        case .gesture: "hand.point.up.left"
        case .axis: "gamecontroller"
        case .application: "app"
        case .device: "dot.radiowaves.left.and.right"
        case .chord: "square.stack"
        case .sequence: "arrow.right"
        case .stroke: "scribble"
        }
    }

    var usesKeyboardService: Bool { leaves.contains(where: \.isKeyboardInput) }
}

extension ContactGesture {
    var title: String {
        switch self {
        case .tap: "tap"
        case .click: "click"
        case .force: "force click"
        case .rest: "rest"
        case .swipeLeft: "swipe left"
        case .swipeRight: "swipe right"
        case .swipeUp: "swipe up"
        case .swipeDown: "swipe down"
        case .pinchIn: "pinch in"
        case .pinchOut: "pinch out"
        case .clockwise: "clockwise rotation"
        case .counterclockwise: "counterclockwise rotation"
        }
    }
}

extension InputPhase {
    var title: String { label.title }
    var symbol: String { label.symbol }

    private var label: (title: String, symbol: String) {
        switch self {
        case .pressed: ("Pressed", "hand.tap")
        case .released: ("Released", "arrow.up.to.line")
        case .alone: ("Tapped alone", "hand.point.up.left")
        case .held: ("Held", "timer")
        case .doublePress: ("Double press", "hand.tap.fill")
        case .delayed: ("Delayed", "clock")
        case .cancelled: ("Cancelled", "xmark")
        case .followedBy: ("Followed by", "arrow.right")
        case .left: ("Dragged left", "arrow.left")
        case .right: ("Dragged right", "arrow.right")
        case .up: ("Dragged up", "arrow.up")
        case .down: ("Dragged down", "arrow.down")
        case .changed: ("Changed", "dial.medium")
        }
    }
}

extension HIDUsage {
    fileprivate var keyTitle: String {
        switch self {
        case .keyboardOrKeypad(.keyboardCapsLock): "⇪ Caps Lock"
        case .keyboardOrKeypad(.keyboardEscape): "⎋ Escape"
        case .keyboardOrKeypad(.keyboardTab): "⇥ Tab"
        case .keyboardOrKeypad(.keyboardSpacebar): "Space"
        case .keyboardOrKeypad(.keyboardReturnEnter): "↩ Return"
        case .keyboardOrKeypad(.keyboardDelete): "⌫ Delete"
        case .keyboardOrKeypad(.keyboardDeleteForward): "⌦ Forward delete"
        case .keyboardOrKeypad(.keyboardUpArrow): "↑ Up"
        case .keyboardOrKeypad(.keyboardDownArrow): "↓ Down"
        case .keyboardOrKeypad(.keyboardLeftArrow): "← Left"
        case .keyboardOrKeypad(.keyboardRightArrow): "→ Right"
        case .genericDesktop(.x): "X axis"
        case .genericDesktop(.y): "Y axis"
        case .genericDesktop(.z): "Z axis"
        case .genericDesktop(.rx): "X rotation"
        case .genericDesktop(.ry): "Y rotation"
        case .genericDesktop(.rz): "Z rotation"
        case .genericDesktop(.wheel): "Wheel"
        case .genericDesktop(.slider): "Slider"
        case .genericDesktop(.dial): "Dial"
        case .genericDesktop(.hatSwitch): "Hat switch"
        default: Modifier.flags(for: self)?.bindingSymbols ?? description
        }
    }
}

extension CGEventFlags {
    nonisolated var bindingSymbols: String {
        let caps = contains(.maskAlphaShift) ? "⇪" : ""
        return caps
            + Modifier.allCases.compactMap { modifier -> String? in
                let symbol = modifier.symbol
                switch modifier.rightKey {
                case let right?:
                    let leftSide = modifier.key.flag.subtracting(modifier.flag)
                    let rightSide = right.flag.subtracting(modifier.flag)
                    return switch intersection(leftSide.union(rightSide)) {
                    case leftSide: "L\(symbol)"
                    case rightSide: "R\(symbol)"
                    case let sides where sides.isEmpty: contains(modifier.flag) ? symbol : nil
                    default: "L\(symbol)R\(symbol)"
                    }
                case nil: return contains(modifier.flag) ? symbol : nil
                }
            }.joined()
    }
}
