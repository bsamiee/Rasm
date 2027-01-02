internal import CoreGraphics
internal import CoreHID
internal import Foundation
internal import InputMapping
internal import Keyboard
internal import Pointer

// --- [RULES] ---------------------------------------------------------------------------

nonisolated extension MappingStage {
    var title: String {
        switch self {
        case .simpleModifications: String(localized: "Substitution")
        case .complexModifications: String(localized: "Rule")
        case .functionKeys: String(localized: "Function keys")
        }
    }

    var hint: String {
        switch self {
        case .simpleModifications: String(localized: "Substitutions run first, and rules see the keys and buttons they send")
        case .complexModifications: String(localized: "Rules run after substitutions and before function keys")
        case .functionKeys: String(localized: "Function keys run after rules")
        }
    }
}

nonisolated extension BindingDisposition {
    var title: String {
        switch self {
        case .run: String(localized: "Run actions")
        case .pass: String(localized: "Pass through")
        case .consume: String(localized: "Block")
        }
    }
}

nonisolated extension ActionTarget {
    var title: String {
        switch self {
        case .focused: String(localized: "Focused")
        case .underPointer: String(localized: "Under pointer")
        }
    }
}

nonisolated extension BindingPhase {
    var title: String { label.title }
    var symbol: String { label.symbol }

    private var label: (title: String, symbol: String) {
        switch self {
        case .pressed: (String(localized: "Pressed"), "hand.tap")
        case .released: (String(localized: "Released"), "arrow.up.to.line")
        case .alone: (String(localized: "Tapped alone"), "hand.point.up.left")
        case .held: (String(localized: "Held"), "timer")
        case .doublePress: (String(localized: "Double press"), "hand.tap.fill")
        case .delayed: (String(localized: "Delayed"), "clock")
        case .cancelled: (String(localized: "Cancelled"), "xmark")
        case .followedBy: (String(localized: "Followed by"), "arrow.right")
        case .otherKey: (String(localized: "Other key"), "arrow.triangle.swap")
        case .allReleased: (String(localized: "All released"), "arrow.up.to.line.compact")
        case .left: (String(localized: "Dragged left"), "arrow.left")
        case .right: (String(localized: "Dragged right"), "arrow.right")
        case .up: (String(localized: "Dragged up"), "arrow.up")
        case .down: (String(localized: "Dragged down"), "arrow.down")
        case .changed: (String(localized: "Changed"), "dial.medium")
        }
    }
}

nonisolated extension BindingTiming.Threshold {
    var title: LocalizedStringResource { label.title }
    var limits: ClosedRange<Double> { label.limits }

    private var label: (title: LocalizedStringResource, limits: ClosedRange<Double>) {
        switch self {
        case .dragDistance: ("Drag distance", 4...80)
        case .wheelDistance: ("Wheel distance", 1...20)
        case .stepPause: ("Step pause", 0...300)
        case .sampling: ("Sampling interval", 0...500)
        case .longPress: ("Long press", 150...1500)
        case .tapAlone: ("Tap alone", 100...3000)
        case .chord: ("Chord", 10...200)
        case .doublePress: ("Double press", 100...800)
        case .debounce: ("Debounce", 0...100)
        case .delay: ("Delayed action", 100...3000)
        case .sequence: ("Sequence gap", 100...3000)
        case .repeatDelay: ("Repeat delay", 0...2000)
        case .repeatInterval: ("Repeat interval", 0...500)
        case .strokeTolerance: ("Stroke tolerance", 0...200)
        }
    }
}

nonisolated extension ChordOptions.Order {
    var title: String {
        switch self {
        case .any: String(localized: "Any")
        case .forward: String(localized: "As listed")
        case .reverse: String(localized: "Reverse")
        }
    }
}

nonisolated extension ChordOptions.Release {
    var title: String {
        switch self {
        case .first: String(localized: "First release")
        case .last: String(localized: "Last release")
        }
    }
}

// --- [CONDITIONS] ----------------------------------------------------------------------

nonisolated extension WindowRegion {
    var title: String {
        switch self {
        case .titleBar: String(localized: "Title bar")
        case .dock: String(localized: "Dock")
        case .menuBar: String(localized: "Menu bar")
        case .notch: String(localized: "Notch")
        case .content: String(localized: "Content")
        }
    }
}

nonisolated extension RuleCondition.Group {
    var title: String {
        switch self {
        case .allOf: String(localized: "All of")
        case .anyOf: String(localized: "Any of")
        case .noneOf: String(localized: "None of")
        }
    }
}

// --- [TRIGGERS] ------------------------------------------------------------------------

nonisolated extension ContactGesture {
    var title: String {
        switch self {
        case .tap: String(localized: "tap")
        case .click: String(localized: "click")
        case .force: String(localized: "force click")
        case .rest: String(localized: "rest")
        case .swipeLeft: String(localized: "swipe left")
        case .swipeRight: String(localized: "swipe right")
        case .swipeUp: String(localized: "swipe up")
        case .swipeDown: String(localized: "swipe down")
        case .pinchIn: String(localized: "pinch in")
        case .pinchOut: String(localized: "pinch out")
        case .clockwise: String(localized: "clockwise rotation")
        case .counterclockwise: String(localized: "counterclockwise rotation")
        }
    }
}

extension Trigger {
    var title: String {
        switch self {
        case .key(let page, let code): HIDUsage(page: page, usage: code).keyTitle
        case .keyCode(let code): Key.Special.byCode[code]?.rawValue.localizedCapitalized ?? KeyboardLayout.current()?.legend(for: code) ?? String(localized: "Key \(code)")
        case .anyUsage(let page): String(localized: "Any usage on page \(page)")
        case .anyKey: String(localized: "Any key")
        case .button(.left): String(localized: "Primary button")
        case .button(.right): String(localized: "Secondary button")
        case .button(.center): String(localized: "Middle button")
        case .button(let button): String(localized: "Button \(button.rawValue + 1)")
        case .anyButton: String(localized: "Any button")
        case .control(let id): String(localized: "Control \(id)")
        case .movement: String(localized: "Pointer motion")
        case .wheel(.horizontal): String(localized: "Side scroll")
        case .wheel(.vertical): String(localized: "Wheel")
        case .wheel(.depth): String(localized: "Thumb wheel")
        case .anyWheel: String(localized: "Any wheel")
        case .gesture(let gesture, let fingers): String(localized: "\(fingers)-finger \(gesture.title)")
        case .axis(let id): HIDUsage.GenericDesktopUsage(rawValue: id).map { HIDUsage.genericDesktop($0).keyTitle } ?? String(localized: "Axis \(id)")
        case .application(.opened): String(localized: "Application opened")
        case .application(.closed): String(localized: "Application closed")
        case .application(.frontmost): String(localized: "Application activated")
        case .device(.connected): String(localized: "Device connected")
        case .device(.disconnected): String(localized: "Device disconnected")
        case .device(.nearby): String(localized: "Device nearby")
        case .device(.worn): String(localized: "Worn")
        case .device(.removed): String(localized: "Removed")
        case .device(.lowBattery): String(localized: "Low battery")
        case .device(.hostChanged): String(localized: "Host changed")
        case .device(.modeChanged): String(localized: "Mode changed")
        case .chord(let keys): keys.map(\.title).joined(separator: " + ")
        case .sequence(let keys): keys.map(\.title).joined(separator: " → ")
        case .stroke(let points): points.isEmpty ? String(localized: "Draw a stroke") : String(localized: "Drawn stroke")
        }
    }

    nonisolated var symbol: String {
        switch self {
        case .key, .keyCode, .anyKey, .anyUsage: "keyboard"
        case .button, .anyButton, .control: "computermouse"
        case .movement: "cursorarrow.motionlines"
        case .wheel, .anyWheel: "dial.medium"
        case .gesture: "hand.point.up.left"
        case .axis: "gamecontroller"
        case .application: "app"
        case .device: "dot.radiowaves.left.and.right"
        case .chord: "square.stack"
        case .sequence: "arrow.right"
        case .stroke: "scribble"
        }
    }
}

extension TriggerBinding { var title: String { required.modifierSymbols + trigger.title } }

extension PhysicalEvent { var title: String { modifiers.modifierSymbols + trigger.title } }

nonisolated extension CGEventFlags {
    var modifierSymbols: String {
        let caps = contains(.maskAlphaShift) ? "⇪" : ""
        return caps
            + Modifier.allCases.compactMap { modifier -> String? in
                let symbol = modifier.symbol
                let left = modifier.key.flag.subtracting(modifier.flag)
                let right = modifier.rightKey.map { $0.flag.subtracting(modifier.flag) } ?? []
                return switch intersection(left.union(right)) {
                case let sides where sides.isEmpty || right.isEmpty: contains(modifier.flag) ? symbol : nil
                case left: "L\(symbol)"
                case right: "R\(symbol)"
                default: "L\(symbol)R\(symbol)"
                }
            }.joined()
    }
}

nonisolated extension HIDUsage {
    var keyTitle: String {
        switch self {
        case .keyboardOrKeypad(.keyboardCapsLock): String(localized: "⇪ Caps Lock")
        case .keyboardOrKeypad(.keyboardEscape): String(localized: "⎋ Escape")
        case .keyboardOrKeypad(.keyboardTab): String(localized: "⇥ Tab")
        case .keyboardOrKeypad(.keyboardSpacebar): String(localized: "Space")
        case .keyboardOrKeypad(.keyboardReturnEnter): String(localized: "↩ Return")
        case .keyboardOrKeypad(.keyboardDelete): String(localized: "⌫ Delete")
        case .keyboardOrKeypad(.keyboardDeleteForward): String(localized: "⌦ Forward delete")
        case .keyboardOrKeypad(.keyboardUpArrow): String(localized: "↑ Up")
        case .keyboardOrKeypad(.keyboardDownArrow): String(localized: "↓ Down")
        case .keyboardOrKeypad(.keyboardLeftArrow): String(localized: "← Left")
        case .keyboardOrKeypad(.keyboardRightArrow): String(localized: "→ Right")
        case .genericDesktop(.x): String(localized: "X axis")
        case .genericDesktop(.y): String(localized: "Y axis")
        case .genericDesktop(.z): String(localized: "Z axis")
        case .genericDesktop(.rx): String(localized: "X rotation")
        case .genericDesktop(.ry): String(localized: "Y rotation")
        case .genericDesktop(.rz): String(localized: "Z rotation")
        case .genericDesktop(.wheel): String(localized: "Wheel")
        case .genericDesktop(.slider): String(localized: "Slider")
        case .genericDesktop(.dial): String(localized: "Dial")
        case .genericDesktop(.hatSwitch): String(localized: "Hat switch")
        default: Modifier.flags(for: self)?.modifierSymbols ?? description
        }
    }
}

// --- [FAILURES] ------------------------------------------------------------------------

nonisolated extension InputMappingError {
    var message: String {
        switch self {
        case .invalidExpression(let fault): String(localized: "The expression stops at line \(fault.line + 1), column \(fault.column + 1). \(fault.message)")
        case .expressionsUnavailable: String(localized: "The expression library is missing or was built for another version of this app.")
        case .invalidPattern(let source): String(localized: "“\(source)” isn’t a valid pattern.")
        case .missingRule: String(localized: "The rule was removed before the binding could be added.")
        }
    }
}

nonisolated extension MappingRefusal {
    var message: String {
        let location = pointer.isEmpty ? "/" : pointer
        return switch reason {
        case .missing: String(localized: "A required value is missing at \(location).")
        case .malformed: String(localized: "The value at \(location) has the wrong format.")
        case .unsupported: String(localized: "The mapping at \(location) cannot be represented.")
        case .conflicting: String(localized: "Multiple actions or values conflict at \(location).")
        case .unknownName(let name): String(localized: "Unknown name \(name) at \(location).")
        case .expression(let error): String(localized: "Invalid expression at \(location). \(error.message)")
        case .sizeLimit(let bytes): String(localized: "The data at \(location) exceeds \(bytes) bytes.")
        case .script(let detail): String(localized: "JavaScript failed at \(location). \(detail)")
        case .document(let detail): String(localized: "Could not process \(location). \(detail)")
        }
    }
}
