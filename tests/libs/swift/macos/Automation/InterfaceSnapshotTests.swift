internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Testing
internal import WindowServer

@testable internal import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct InterfaceSnapshotTests {
    @Test
    func applicationRootDoesNotBecomeAWindow() {
        let application = AccessibilityElement(
            id: 1,
            values: [.role: .text(value: NSAccessibility.Role.application.rawValue)],
            actions: [],
            window: nil,
            descriptions: [:],
            settable: nil,
            rows: nil,
        )
        let window = AccessibilityElement(
            id: 2,
            values: [.role: .text(value: NSAccessibility.Role.window.rawValue)],
            actions: [],
            window: nil,
            descriptions: [:],
            settable: nil,
            rows: nil,
        )
        let snapshot = AccessibilitySnapshot(
            elements: [application, window],
            roots: [application.id, window.id],
            windows: [],
            documents: [],
            regular: true,
            focused: nil,
            truncated: [],
            extras: nil,
        )

        expectNoDifference(Container.Kind(application, root: true, in: snapshot), nil)
        expectNoDifference(Container.Kind(window, root: true, in: snapshot), .window)
    }

    @Test
    func labelsEachItemOfADrawnMenuFromRecognizedSideTableSkippingTrailingCells() {
        let menu = InstanceState.Window(
            owner: 501,
            number: 61,
            frame: CGRect(x: 300, y: 120, width: 220, height: 90),
            layer: 101,
            onScreen: true,
        )
        func line(_ text: String, at imageFrame: CGRect, enabled: Bool, trailing: Bool = false) -> RecognizedText {
            RecognizedText(text: text, frame: imageFrame.offsetBy(dx: menu.frame.minX, dy: menu.frame.minY), imageFrame: imageFrame, enabled: enabled, trailing: trailing)
        }
        let lines: [RecognizedText] = [
            line("Edit", at: CGRect(x: 10, y: 5, width: 60, height: 18), enabled: false),
            line("Copy", at: CGRect(x: 10, y: 30, width: 60, height: 18), enabled: true),
            line("26C", at: CGRect(x: 170, y: 30, width: 30, height: 18), enabled: true, trailing: true),
            line("Paste Style", at: CGRect(x: 10, y: 55, width: 90, height: 18), enabled: false),
        ]
        let snapshot = AccessibilitySnapshot(
            elements: [],
            roots: [],
            windows: [menu],
            documents: [],
            regular: true,
            focused: nil,
            truncated: [],
            extras: nil,
            recognized: [menu.number: lines],
        )
        var interned: [Locator] = []
        let tree = InterfaceTree(snapshot, sequence: 0) { locator in
            interned.append(locator)
            return interned.count - 1
        }
        let items: [Control] = tree.containers.flatMap(\.controls).filter { control in control.kind == .item }
        expectNoDifference(
            items.map(\.label),
            [Control.Label(text: "Edit", source: .recognized), Control.Label(text: "Copy", source: .recognized), Control.Label(text: "Paste Style", source: .recognized)],
        )
        expectNoDifference(items.map(\.enabled), [false, true, false])
    }

    @Test
    func suppressesPasswordTextValueAndProjectsNonEmptyControlLabel() {
        let window = AccessibilityElement(
            id: 9,
            values: [
                .role: .text(value: NSAccessibility.Role.window.rawValue),
                .children: .list(values: [.element(id: 10)]),
            ],
            actions: [],
            window: 9,
            descriptions: [:],
            settable: nil,
            rows: nil,
        )
        let secureField = AccessibilityElement(
            id: 10,
            values: [
                .role: .text(value: NSAccessibility.Role.textField.rawValue),
                .subrole: .text(value: NSAccessibility.Subrole.secureTextField.rawValue),
                .title: .text(value: "Password"),
                .value: .text(value: "secret-123"),
                .enabled: .bool(value: true),
            ],
            actions: [],
            window: 9,
            descriptions: [:],
            settable: nil,
            rows: nil,
        )
        let snapshot = AccessibilitySnapshot(
            elements: [window, secureField],
            roots: [window.id],
            windows: [],
            documents: [],
            regular: true,
            focused: nil,
            truncated: [],
            extras: nil,
        )
        var interned: [Locator] = []
        let tree = InterfaceTree(snapshot, sequence: 0) { locator in
            interned.append(locator)
            return interned.count - 1
        }
        let control = tree.containers.flatMap(\.controls).first
        expectNoDifference(control?.kind, .text)
        expectNoDifference(control?.value, nil)
        expectNoDifference(control?.label, Control.Label(text: "Password", source: nil))
    }
}
