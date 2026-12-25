internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Foundation
internal import OrderedCollections
internal import Synchronization
internal import Testing
internal import WindowServer

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

extension ElementID: ExpressibleByIntegerLiteral { init(integerLiteral value: Int) { self.init(rawValue: value) } }

private final class LocatorTable: Sendable {
    private let held = Mutex<OrderedSet<Locator>>([])

    func intern(_ locator: Locator) -> Int { held.withLock { held in held.append(locator).index } }
}

private struct RenderedTree: Decodable {
    struct Node: Decodable {
        let locator: String?
        let positional: Bool?
        let children: [Node]?
    }

    let elements: [Node]
}

// --- [TESTS] ---------------------------------------------------------------------------

struct InterfaceSnapshotTests {
    @Test func prolongedAccessibilitySilenceClearsOnANewReply() {
        let started = ContinuousClock.now
        let timeout = Duration.seconds(1)
        let halfway = started.advanced(by: timeout / 2)
        let deadline = started.advanced(by: timeout)
        var state = ApplicationSession.ReconciliationState()

        state.recordAccessibilityReply(false, asked: started, checked: halfway)
        #expect(!state.accessibilityStalled(after: timeout))
        state.recordAccessibilityReply(false, asked: halfway, checked: deadline)
        #expect(state.accessibilityStalled(after: timeout))
        state.recordAccessibilityReply(true, asked: deadline, checked: deadline)
        state.recordAccessibilityReply(false, asked: halfway, checked: deadline.advanced(by: timeout))
        #expect(!state.accessibilityStalled(after: timeout))
    }

    @Test func applicationRootDoesNotBecomeAWindow() {
        let application = AccessibilityElement<ElementID>(
            id: 1, values: [.role: .text(value: NSAccessibility.Role.application.rawValue)], actions: [], window: nil, descriptions: [:], settable: nil, rows: nil)
        let window = AccessibilityElement<ElementID>(id: 2, values: [.role: .text(value: NSAccessibility.Role.window.rawValue)], actions: [], window: nil, descriptions: [:], settable: nil, rows: nil)
        let snapshot = AccessibilitySnapshot(elements: [application, window], roots: [application.id, window.id], windows: [], documents: [], regular: true, focused: nil, truncated: [], bars: [:])

        expectNoDifference(application.containerKind(root: true, in: snapshot), nil)
        expectNoDifference(window.containerKind(root: true, in: snapshot), .window)
    }

    @Test func labelsEachItemOfADrawnMenuFromRecognizedSideTableSkippingTrailingCells() {
        let menu = InstanceState.Window(owner: 501, number: 61, frame: CGRect(x: 300, y: 120, width: 220, height: 90), layer: 101, onScreen: true, presented: true)
        func line(_ text: String, at imageFrame: CGRect, enabled: Bool, trailing: Bool = false) -> RecognizedText {
            RecognizedText(text: text, frame: imageFrame.offsetBy(dx: menu.frame.minX, dy: menu.frame.minY), imageFrame: imageFrame, enabled: enabled, trailing: trailing)
        }
        let lines: [RecognizedText] = [
            line("Edit", at: CGRect(x: 10, y: 5, width: 60, height: 18), enabled: false), line("Copy", at: CGRect(x: 10, y: 30, width: 60, height: 18), enabled: true),
            line("26C", at: CGRect(x: 170, y: 30, width: 30, height: 18), enabled: true, trailing: true), line("Paste Style", at: CGRect(x: 10, y: 55, width: 90, height: 18), enabled: false)
        ]
        let snapshot = AccessibilitySnapshot(elements: [], roots: [], windows: [menu], documents: [], regular: true, focused: nil, truncated: [], bars: [:], recognized: [menu.number: lines])
        let tree = InterfaceTree(snapshot, sequence: 0, ref: LocatorTable().intern)
        let items: [Control] = tree.containers.flatMap(\.controls).filter { control in control.kind == .item }
        expectNoDifference(
            items.map(\.label), [Control.Label(text: "Edit", source: .recognized), Control.Label(text: "Copy", source: .recognized), Control.Label(text: "Paste Style", source: .recognized)])
        expectNoDifference(items.map(\.enabled), [false, true, false])
    }

    @Test(arguments: [[NSAccessibility.Attribute.subrole: AttributeValue<ElementID>.text(value: NSAccessibility.Subrole.secureTextField.rawValue)], [.containsProtectedContent: .bool(value: true)]])
    func suppressesProtectedTextAndProjectsItsLabel(mark: [NSAccessibility.Attribute: AttributeValue<ElementID>]) {
        let window = AccessibilityElement<ElementID>(
            id: 9, values: [.role: .text(value: NSAccessibility.Role.window.rawValue), .children: .list(values: [.element(id: 10)])], actions: [], window: 9, descriptions: [:], settable: nil,
            rows: nil)
        let secureField = AccessibilityElement<ElementID>(
            id: 10,
            values: [.role: .text(value: NSAccessibility.Role.textField.rawValue), .title: .text(value: "Password"), .value: .text(value: "secret-123"), .enabled: .bool(value: true)].merging(mark) {
                _, marked in marked
            }, actions: [], window: 9, descriptions: [:], settable: nil, rows: nil)
        let snapshot = AccessibilitySnapshot(elements: [window, secureField], roots: [window.id], windows: [], documents: [], regular: true, focused: nil, truncated: [], bars: [:])
        let tree = InterfaceTree(snapshot, sequence: 0, ref: LocatorTable().intern)
        let control = tree.containers.flatMap(\.controls).first
        expectNoDifference(control?.kind, .text)
        expectNoDifference(control?.value, nil)
        expectNoDifference(control?.label, Control.Label(text: "Password", source: nil))
    }

    @Test func namesTheAnsweringButtonsOfAFilePanelAndKeepsTheAccountOutOfItsLocators() throws {
        let panel = AccessibilityElement<ElementID>(
            id: 1,
            values: [
                .role: .text(value: NSAccessibility.Role.window.rawValue), .modal: .bool(value: true), .title: .text(value: "Open for Jane Doe"),
                .children: .list(values: [.element(id: 2), .element(id: 3), .element(id: 4)])
            ], actions: [], window: 100, descriptions: [:], settable: nil, rows: nil)
        let buttons = [("NewFolder", "New Folder"), ("CancelButton", "Cancel"), ("OKButton", "Open")].enumerated().map { offset, button in
            AccessibilityElement<ElementID>(
                id: ElementID(rawValue: offset + 2),
                values: [.role: .text(value: NSAccessibility.Role.button.rawValue), .parent: .element(id: 1), .identifier: .text(value: button.0), .title: .text(value: button.1)], actions: [.press],
                window: 100, descriptions: [:], settable: nil, rows: nil)
        }
        let snapshot = AccessibilitySnapshot(elements: [panel] + buttons, roots: [panel.id], windows: [], documents: [], regular: true, focused: nil, truncated: [], bars: [:])
        let tree = InterfaceTree(snapshot, sequence: 0, account: [("Jane Doe", URL(filePath: "/Users/jane", directoryHint: .isDirectory))], ref: LocatorTable().intern)
        let container = try #require(tree.containers.first)
        let label = { (ref: Int?) in container.controls.first { control in control.ref == ref }?.label?.text }
        expectNoDifference([label(container.default), label(container.cancel)], ["Open", "Cancel"])
        #expect(try !container.locator.text().contains("jane"))
    }

    @Test func omitsDefaultWireFieldsAndProjectsModalSheetUnderParentWindow() throws {
        let window = AccessibilityElement<ElementID>(
            id: 1, values: [.role: .text(value: NSAccessibility.Role.window.rawValue), .identifier: .text(value: "main"), .children: .list(values: [.element(id: 2)])], actions: [], window: 100,
            descriptions: [:], settable: nil, rows: nil)
        let sheet = AccessibilityElement<ElementID>(
            id: 2,
            values: [
                .role: .text(value: NSAccessibility.Role.sheet.rawValue), .parent: .element(id: 1), .title: .text(value: "Confirm"), .children: .list(values: [.element(id: 3)]),
                .position: .point(value: CGPoint(x: 40, y: 60)), .size: .size(value: CGSize(width: 300, height: 140))
            ], actions: [], window: 101, descriptions: [:], settable: nil, rows: nil)
        let button = AccessibilityElement<ElementID>(
            id: 3, values: [.role: .text(value: NSAccessibility.Role.button.rawValue), .parent: .element(id: 2), .title: .text(value: "Delete")], actions: [.press], window: 101, descriptions: [:],
            settable: nil, rows: nil)
        let snapshot = AccessibilitySnapshot(elements: [window, sheet, button], roots: [window.id], windows: [], documents: [], regular: true, focused: nil, truncated: [], bars: [:], full: [sheet.id])
        let tree = InterfaceTree(snapshot, sequence: 1, ref: LocatorTable().intern)
        let projectedSheet = try #require(tree.containers.first { container in container.kind == .sheet })
        expectNoDifference(projectedSheet.modal, true)
        expectNoDifference(projectedSheet.prompting, true)
        expectNoDifference(try projectedSheet.locator.text(), #"[{"key":{"identifier":{"value":"main"}},"role":"AXWindow"},{"key":{"label":{"value":"confirm"}},"role":"AXSheet"}]"#)
        let expectedButtonLocator =
            #"[{"key":{"identifier":{"value":"main"}},"role":"AXWindow"},{"key":{"label":{"value":"confirm"}},"role":"AXSheet"},{"key":{"label":{"value":"delete"}},"role":"AXButton"}]"#
        expectNoDifference(try projectedSheet.controls.first?.locator.text(), expectedButtonLocator)
        let rendered = try JSONDecoder().decode(RenderedTree.self, from: JSONEncoder(outputFormatting: [.sortedKeys, .withoutEscapingSlashes]).encode(tree))
        let windowNode: RenderedTree.Node = try #require(rendered.elements.first)
        let sheetNode: RenderedTree.Node = try #require(windowNode.children?.first)
        let leaf: RenderedTree.Node = try #require(sheetNode.children?.first)
        expectNoDifference(leaf.positional, nil)
        expectNoDifference(leaf.children == nil, true)
        expectNoDifference(leaf.locator, expectedButtonLocator)
    }

    @Test func stabilizesSwiftUISheetLocatorViaWindowAttributeAndAvoidsDuplicateTruncatedWindow() throws {
        let application = AccessibilityElement<ElementID>(
            id: 1, values: [.role: .text(value: NSAccessibility.Role.application.rawValue)], actions: [], window: nil, descriptions: [:], settable: nil, rows: nil)
        let window = AccessibilityElement<ElementID>(
            id: 2, values: [.role: .text(value: NSAccessibility.Role.window.rawValue), .identifier: .text(value: "main"), .children: .list(values: [.element(id: 3)])], actions: [], window: 500,
            descriptions: [:], settable: nil, rows: nil)
        let sheet = AccessibilityElement<ElementID>(
            id: 3, values: [.role: .text(value: NSAccessibility.Role.sheet.rawValue), .parent: .element(id: 1), .window: .element(id: 2), .title: .text(value: "Details")], actions: [], window: 501,
            descriptions: [:], settable: nil, rows: nil)
        let drawn = InstanceState.Window(owner: 501, number: 500, frame: CGRect(x: 0, y: 0, width: 900, height: 600), layer: 0, onScreen: true, presented: true)
        let snapshot = AccessibilitySnapshot(
            elements: [application, window, sheet], roots: [window.id, sheet.id], windows: [drawn], documents: [], regular: true, focused: nil, truncated: [window.id], bars: [:])
        let intern = LocatorTable().intern
        let walk1 = InterfaceTree(
            AccessibilitySnapshot(elements: [application, window, sheet], roots: [sheet.id], windows: [drawn], documents: [], regular: true, focused: nil, truncated: [], bars: [:]), sequence: 1,
            ref: intern)
        let tree = InterfaceTree(snapshot, sequence: 2, ref: intern)
        expectNoDifference(tree.containers.count { container in container.window == 500 }, 1)
        let walk1Sheet = try #require(walk1.containers.first { container in container.kind == .sheet })
        let projectedSheet = try #require(tree.containers.first { container in container.kind == .sheet })
        expectNoDifference(walk1Sheet.locator, projectedSheet.locator)
        expectNoDifference(walk1Sheet.ref, projectedSheet.ref)
        expectNoDifference(walk1Sheet.parent, projectedSheet.parent)
        expectNoDifference(projectedSheet.parent, tree.containers.first { container in container.window == 500 }?.ref)
    }

    @Test func filtersScrollBarButtonsLabelsColumnRowsAndWebLinks() throws {
        let frameWindow = AccessibilityElement<ElementID>(
            id: 1,
            values: [
                .role: .text(value: NSAccessibility.Role.window.rawValue), .position: .point(value: .zero), .size: .size(value: CGSize(width: 900, height: 600)),
                .children: .list(values: [.element(id: 2), .element(id: 4), .element(id: 7)])
            ], actions: [], window: nil, descriptions: [:], settable: nil, rows: nil)
        let scrollBar = AccessibilityElement<ElementID>(
            id: 2, values: [.role: .text(value: NSAccessibility.Role.scrollBar.rawValue), .children: .list(values: [.element(id: 3)])], actions: [], window: 600, descriptions: [:], settable: nil,
            rows: nil)
        let scrollArrow = AccessibilityElement<ElementID>(
            id: 3, values: [.role: .text(value: NSAccessibility.Role.button.rawValue), .title: .text(value: "increment arrow")], actions: [.press], window: 600, descriptions: [:], settable: nil,
            rows: nil)
        let list = AccessibilityElement<ElementID>(
            id: 4, values: [.role: .text(value: NSAccessibility.Role.list.rawValue), .children: .list(values: [.element(id: 5)])], actions: [], window: 600, descriptions: [:], settable: nil, rows: 1)
        let columnRow = AccessibilityElement<ElementID>(
            id: 5, values: [.role: .text(value: NSAccessibility.Role.group.rawValue), .titleUIElement: .element(id: 6), .children: .list(values: [.element(id: 6)])], actions: [], window: 600,
            descriptions: [:], settable: nil, rows: nil)
        let rowField = AccessibilityElement<ElementID>(
            id: 6, values: [.role: .text(value: NSAccessibility.Role.textField.rawValue), .value: .text(value: "finder-test.txt")], actions: [], window: 600, descriptions: [:], settable: nil,
            rows: nil)
        let webArea = AccessibilityElement<ElementID>(
            id: 7, values: [.role: .text(value: NSAccessibility.Role.webAreaRole.rawValue), .children: .list(values: [.element(id: 8), .element(id: 10)])], actions: [], window: 600, descriptions: [:],
            settable: nil, rows: nil)
        let chromeLink = AccessibilityElement<ElementID>(
            id: 8, values: [.role: .text(value: NSAccessibility.Role.link.rawValue), .title: .text(value: "Help"), .children: .list(values: [.element(id: 9)])], actions: [.showMenu], window: 600,
            descriptions: [:], settable: nil, rows: nil)
        let linkText = AccessibilityElement<ElementID>(
            id: 9,
            values: [
                .role: .text(value: NSAccessibility.Role.staticText.rawValue), .value: .text(value: "Help"), .position: .point(value: CGPoint(x: 10, y: 10)),
                .size: .size(value: CGSize(width: 40, height: 14))
            ], actions: [], window: 600, descriptions: [:], settable: nil, rows: nil)
        let webProse = AccessibilityElement<ElementID>(
            id: 10,
            values: [
                .role: .text(value: NSAccessibility.Role.staticText.rawValue), .value: .text(value: "Welcome to Wikipedia"), .position: .point(value: CGPoint(x: 10, y: 40)),
                .size: .size(value: CGSize(width: 180, height: 18))
            ], actions: [], window: 600, descriptions: [:], settable: nil, rows: nil)
        let drawn = InstanceState.Window(owner: 600, number: 600, frame: CGRect(x: 0, y: 0, width: 900, height: 600), layer: 0, onScreen: true, presented: true)
        let snapshot = AccessibilitySnapshot(
            elements: [frameWindow, scrollBar, scrollArrow, list, columnRow, rowField, webArea, chromeLink, linkText, webProse], roots: [frameWindow.id], windows: [drawn], documents: [],
            regular: true, focused: nil, truncated: [], bars: [:])
        let tree = InterfaceTree(snapshot, sequence: 4, ref: LocatorTable().intern)
        expectNoDifference(tree.containers.count { container in container.kind == .window }, 1)
        let main = try #require(tree.containers.first { container in container.kind == .window })
        expectNoDifference(main.controls.map(\.kind), [.collection, .row])
        expectNoDifference(main.controls.last?.label?.text, "finder-test.txt")
        let web = try #require(tree.containers.first { container in container.kind == .web })
        expectNoDifference(web.controls.map(\.kind), [.action])
        expectNoDifference(web.controls.map { control in control.label?.text }, ["Help"])
        expectNoDifference(web.text, ["Welcome to Wikipedia"])
    }

    @Test func preservesButtonsSearchFieldLabelsRowFilenamesAndClearsEmptyOrUrlValues() {
        let window = AccessibilityElement<ElementID>(
            id: 1,
            values: [
                .role: .text(value: NSAccessibility.Role.window.rawValue),
                .children: .list(values: [.element(id: 2), .element(id: 3), .element(id: 4), .element(id: 5), .element(id: 6), .element(id: 7)])
            ], actions: [], window: 10, descriptions: [:], settable: nil, rows: nil)
        let cancel = AccessibilityElement<ElementID>(
            id: 2, values: [.role: .text(value: NSAccessibility.Role.button.rawValue), .title: .text(value: "Cancel"), .minValue: .integer(value: 0), .maxValue: .integer(value: 0)], actions: [.press],
            window: 10, descriptions: [:], settable: nil, rows: nil)
        let done = AccessibilityElement<ElementID>(
            id: 3, values: [.role: .text(value: NSAccessibility.Role.button.rawValue), .title: .text(value: "Done"), .required: .bool(value: false)], actions: [.press], window: 10, descriptions: [:],
            settable: nil, rows: nil)
        let search = AccessibilityElement<ElementID>(
            id: 4,
            values: [
                .role: .text(value: NSAccessibility.Role.textField.rawValue), .subrole: .text(value: NSAccessibility.Subrole.searchField.rawValue), .title: .text(value: "Search"),
                .value: .text(value: "1PASS")
            ], actions: [], window: 10, descriptions: [:], settable: true, rows: nil)
        let textLabel = AccessibilityElement<ElementID>(
            id: 5,
            values: [
                .role: .text(value: NSAccessibility.Role.staticText.rawValue), .value: .text(value: "Connected"), .position: .point(value: CGPoint(x: 10, y: 10)),
                .size: .size(value: CGSize(width: 80, height: 16))
            ], actions: [], window: 10, descriptions: [:], settable: nil, rows: nil)
        let emptyLabel = AccessibilityElement<ElementID>(
            id: 6,
            values: [
                .role: .text(value: NSAccessibility.Role.staticText.rawValue), .value: .text(value: "   "), .position: .point(value: CGPoint(x: 10, y: 30)),
                .size: .size(value: CGSize(width: 80, height: 16))
            ], actions: [], window: 10, descriptions: [:], settable: nil, rows: nil)
        let row = AccessibilityElement<ElementID>(
            id: 7, values: [.role: .text(value: NSAccessibility.Role.row.rawValue), .filename: .text(value: "finder-test.txt")], actions: [], window: 10, descriptions: [:], settable: nil, rows: nil)
        let snapshot = AccessibilitySnapshot(
            elements: [window, cancel, done, search, textLabel, emptyLabel, row], roots: [window.id], windows: [], documents: [], regular: true, focused: nil, truncated: [], bars: [:])
        let tree = InterfaceTree(snapshot, sequence: 3, ref: LocatorTable().intern)
        let controls: [Control] = tree.containers.flatMap(\.controls)
        expectNoDifference(controls.map(\.kind), [.action, .action, .text, .label, .row])
        expectNoDifference(controls.map { control in control.label?.text }, ["Cancel", "Done", "Search", "Connected", "finder-test.txt"])
        expectNoDifference(controls[0].range, nil)
        expectNoDifference(controls[1].required, nil)
        expectNoDifference(AttributeScalar?.none.states(.text(""), emptyAllowsNewline: true), true)
        expectNoDifference(AttributeScalar.text("\n").states(.text(""), emptyAllowsNewline: true), true)
        expectNoDifference(AttributeScalar.text("en.wikipedia.org/wiki/Special:Search").states(.text("https://en.wikipedia.org/wiki/Special:Search")), true)
    }

    @Test func aPictureIsNamedByTheDescriptionInsideItsFileBeforeItsFileName() {
        let picture = AccessibilityElement<ElementID>(
            id: 1, values: [.role: .text(value: NSAccessibility.Role.image.rawValue), .embeddedImageDescriptionAttribute: .text(value: "Harbor at dusk"), .filename: .text(value: "IMG_0412.jpg")],
            actions: [], window: nil, descriptions: [:], settable: nil, rows: nil)
        expectNoDifference(picture.label(recognized: nil)?.text, "Harbor at dusk")
    }

    @Test func anchorsOpenContainersWithoutCollisionSuppressesWebRowLabelsAndKeepsUnscrolledText() throws {
        let intern = LocatorTable().intern
        let firstWindow = AccessibilityElement<ElementID>(
            id: 1, values: [.role: .text(value: NSAccessibility.Role.window.rawValue), .title: .text(value: "New Tab"), .children: .list(values: [.element(id: 2)])], actions: [], window: 700,
            descriptions: [:], settable: nil, rows: nil)
        let scrollArea = AccessibilityElement<ElementID>(
            id: 2,
            values: [
                .role: .text(value: NSAccessibility.Role.scrollArea.rawValue), .parent: .element(id: 1), .position: .point(value: .zero), .size: .size(value: CGSize(width: 400, height: 300)),
                .children: .list(values: [.element(id: 3)])
            ], actions: [], window: 700, descriptions: [:], settable: nil, rows: nil)
        let webArea = AccessibilityElement<ElementID>(
            id: 3, values: [.role: .text(value: NSAccessibility.Role.webAreaRole.rawValue), .parent: .element(id: 2), .children: .list(values: [.element(id: 4)])], actions: [], window: nil,
            descriptions: [:], settable: nil, rows: nil)
        let table = AccessibilityElement<ElementID>(
            id: 4, values: [.role: .text(value: NSAccessibility.Role.table.rawValue), .parent: .element(id: 3), .children: .list(values: [.element(id: 5)])], actions: [], window: nil,
            descriptions: [:], settable: nil, rows: 1)
        let row = AccessibilityElement<ElementID>(
            id: 5, values: [.role: .text(value: NSAccessibility.Role.row.rawValue), .parent: .element(id: 4), .children: .list(values: [.element(id: 6), .element(id: 7)])], actions: [], window: nil,
            descriptions: [:], settable: nil, rows: nil)
        let rowLabel = AccessibilityElement<ElementID>(
            id: 6,
            values: [
                .role: .text(value: NSAccessibility.Role.staticText.rawValue), .parent: .element(id: 5), .value: .text(value: "Designed by"), .position: .point(value: CGPoint(x: 10, y: 20)),
                .size: .size(value: CGSize(width: 90, height: 16))
            ], actions: [], window: nil, descriptions: [:], settable: nil, rows: nil)
        let link = AccessibilityElement<ElementID>(
            id: 7,
            values: [
                .role: .text(value: NSAccessibility.Role.link.rawValue), .parent: .element(id: 5), .title: .text(value: "Chris Lattner"), .position: .point(value: CGPoint(x: 100, y: 290)),
                .size: .size(value: CGSize(width: 80, height: 40))
            ], actions: [.press], window: nil, descriptions: [:], settable: nil, rows: nil)
        let initial = InterfaceTree(
            AccessibilitySnapshot(
                elements: [firstWindow, scrollArea, webArea, table, row, rowLabel, link], roots: [firstWindow.id], windows: [], documents: [], regular: true, focused: nil, truncated: [], bars: [:]),
            sequence: 1, ref: intern)
        let initialWindow = try #require(initial.containers.first { container in container.kind == .window })
        let initialWeb = try #require(initial.containers.first { container in container.kind == .web })
        expectNoDifference(initialWeb.controls.map(\.kind), [.collection, .row, .action])
        expectNoDifference(initialWeb.text, ["Designed by"])

        let renamedWindow = AccessibilityElement<ElementID>(
            id: 1, values: [.role: .text(value: NSAccessibility.Role.window.rawValue), .title: .text(value: "Wikipedia"), .children: .list(values: [.element(id: 2)])], actions: [], window: 700,
            descriptions: [:], settable: nil, rows: nil)
        let secondWindow = AccessibilityElement<ElementID>(
            id: 8, values: [.role: .text(value: NSAccessibility.Role.window.rawValue), .title: .text(value: "New Tab"), .children: .list(values: [.element(id: 9)])], actions: [], window: 701,
            descriptions: [:], settable: nil, rows: nil)
        let shortText = AccessibilityElement<ElementID>(
            id: 9,
            values: [
                .role: .text(value: NSAccessibility.Role.textArea.rawValue), .parent: .element(id: 8), .value: .text(value: "First line alpha\nSecond line delta!"),
                .visibleCharacterRange: .range(location: 0, length: 34)
            ], actions: [], window: 701, descriptions: [:], settable: true, rows: nil)
        let anchored = InterfaceTree(
            AccessibilitySnapshot(
                elements: [renamedWindow, scrollArea, webArea, table, row, rowLabel, link, secondWindow, shortText], roots: [renamedWindow.id, secondWindow.id], windows: [], documents: [],
                regular: true, focused: nil, truncated: [], bars: [:],
                anchors: [
                    renamedWindow.id: AccessibilitySnapshot.Anchor(locator: initialWindow.locator, parent: nil, window: initialWindow.window, title: initialWindow.title),
                    webArea.id: AccessibilitySnapshot.Anchor(locator: initialWeb.locator, parent: initialWindow.ref, window: initialWindow.window, title: initialWeb.title)
                ]), sequence: 2, ref: intern)
        let windows = anchored.containers.filter { container in container.kind == .window }
        expectNoDifference(windows.count, 2)
        expectNoDifference(windows[0].ref, initialWindow.ref)
        expectNoDifference(windows[0].title, "Wikipedia")
        #expect(windows[1].ref != initialWindow.ref)
        let anchoredWeb = try #require(anchored.containers.first { container in container.kind == .web })
        expectNoDifference(anchoredWeb.ref, initialWeb.ref)
        expectNoDifference(anchoredWeb.parent, initialWindow.ref)
        expectNoDifference(anchoredWeb.controls.first { control in control.kind == .action }?.frame, CGRect(x: 100, y: 290, width: 80, height: 10))
        expectNoDifference(windows[1].controls.first?.value, .text(value: "First line alpha\nSecond line delta!"))
        expectNoDifference(shortText.visibleValue(scrollable: true), .text(value: "First line alpha\nSecond line delta"))

        let menuBar = AccessibilityElement<ElementID>(
            id: 20, values: [.role: .text(value: NSAccessibility.Role.menuBar.rawValue)], actions: [], window: nil, descriptions: [:], settable: nil, rows: nil)
        let opaqueRow = InstanceState.Window(owner: 501, number: 901, frame: CGRect(x: 0, y: 39, width: 1200, height: 800), layer: 0, onScreen: true, presented: true)
        let withMenuBar = InterfaceTree(
            AccessibilitySnapshot(elements: [menuBar], roots: [menuBar.id], windows: [opaqueRow], documents: [], regular: true, focused: nil, truncated: [], bars: [menuBar.id: .menuBar]), sequence: 3,
            ref: intern)
        let withoutMenuBar = InterfaceTree(
            AccessibilitySnapshot(elements: [], roots: [], windows: [opaqueRow], documents: [], regular: true, focused: nil, truncated: [], bars: [:]), sequence: 4, ref: intern)
        let opaqueWithBar = try #require(withMenuBar.containers.first { container in container.kind == .window })
        let opaqueWithoutBar = try #require(withoutMenuBar.containers.first { container in container.kind == .window })
        expectNoDifference(opaqueWithBar.ref, opaqueWithoutBar.ref)
        expectNoDifference(opaqueWithBar.locator, opaqueWithoutBar.locator)
    }

    @Test func climbedAncestorHeadersAreNotTreatedAsOpaqueHosts() throws {
        let window = AccessibilityElement<ElementID>(
            id: 1, values: [.role: .text(value: NSAccessibility.Role.window.rawValue), .identifier: .text(value: "main")], actions: [], window: 800, descriptions: [:], settable: nil, rows: nil)
        let sheet = AccessibilityElement<ElementID>(
            id: 2,
            values: [
                .role: .text(value: NSAccessibility.Role.sheet.rawValue), .parent: .element(id: 1), .title: .text(value: "Details"), .children: .list(values: [.element(id: 3)]),
                .position: .point(value: CGPoint(x: 80, y: 60)), .size: .size(value: CGSize(width: 400, height: 240))
            ], actions: [], window: 801, descriptions: [:], settable: nil, rows: nil)
        let save = AccessibilityElement<ElementID>(
            id: 3, values: [.role: .text(value: NSAccessibility.Role.button.rawValue), .parent: .element(id: 2), .title: .text(value: "Save")], actions: [.press], window: 801, descriptions: [:],
            settable: nil, rows: nil)
        var hostRow = InstanceState.Window(owner: 501, number: 800, frame: CGRect(x: 0, y: 0, width: 900, height: 600), layer: 0, onScreen: true, presented: true)
        hostRow.container = 0
        let sheetRow = InstanceState.Window(owner: 501, number: 801, frame: CGRect(x: 80, y: 60, width: 400, height: 240), layer: 10, onScreen: true, presented: true)
        let snapshot = AccessibilitySnapshot(
            elements: [window, sheet, save], roots: [window.id, sheet.id], windows: [hostRow, sheetRow], documents: [], regular: true, focused: nil, truncated: [], bars: [:], full: [sheet.id],
            headers: [window.id])
        let (_, hosts, drawn) = snapshot.coverage(within: 2)
        expectNoDifference(hosts[800], nil)
        expectNoDifference(drawn.map(\.window.number), [])
        let tree = InterfaceTree(snapshot, sequence: 1, ref: LocatorTable().intern)
        let projectedSheet = try #require(tree.containers.first { container in container.kind == .sheet })
        expectNoDifference(projectedSheet.opaque, false)
        expectNoDifference(projectedSheet.controls.map { control in control.label?.text }, ["Save"])
    }

    @Test func menuContainerUsesOpenerTitleAndStaysClosedWithoutOnScreenWindow() throws {
        let menu = AccessibilityElement<ElementID>(
            id: 1,
            values: [
                .role: .text(value: NSAccessibility.Role.menu.rawValue), .title: .text(value: "MainMenu"), .position: .point(value: CGPoint(x: 10, y: 30)),
                .size: .size(value: CGSize(width: 200, height: 120)), .children: .list(values: [.element(id: 2)])
            ], actions: [], window: nil, descriptions: [:], settable: nil, rows: nil)
        let item = AccessibilityElement<ElementID>(
            id: 2, values: [.role: .text(value: NSAccessibility.Role.menuItem.rawValue), .parent: .element(id: 1), .title: .text(value: "New")], actions: [.press], window: nil, descriptions: [:],
            settable: nil, rows: nil)
        let anchor = AccessibilitySnapshot.Anchor(locator: Locator(steps: [.init(role: .element(.menu), key: .sole)]), parent: 0, window: nil, title: "File")
        let mainWindow = InstanceState.Window(owner: 501, number: 910, frame: CGRect(x: 0, y: 0, width: 900, height: 600), layer: 0, onScreen: true, presented: true)
        let closedTree = InterfaceTree(
            AccessibilitySnapshot(
                elements: [menu, item], roots: [menu.id], windows: [mainWindow], documents: [], regular: true, focused: nil, truncated: [], bars: [:], full: [menu.id], anchors: [menu.id: anchor]),
            sequence: 1, ref: LocatorTable().intern)
        let closedMenu = try #require(closedTree.containers.first { container in container.kind == .menu })
        expectNoDifference(closedMenu.title, "File")
        expectNoDifference(closedMenu.closed, true)

        let menuWindow = InstanceState.Window(
            owner: 501, number: 911, frame: CGRect(x: 10, y: 30, width: 200, height: 120), layer: CGWindowLevelForKey(.popUpMenuWindow), onScreen: true, presented: true)
        let openTree = InterfaceTree(
            AccessibilitySnapshot(
                elements: [menu, item], roots: [menu.id], windows: [mainWindow, menuWindow], documents: [], regular: true, focused: nil, truncated: [], bars: [:], full: [menu.id],
                anchors: [menu.id: anchor]), sequence: 2, ref: LocatorTable().intern)
        let openMenu = try #require(openTree.containers.first { container in container.kind == .menu })
        expectNoDifference(openMenu.title, "File")
        expectNoDifference(openMenu.closed, false)
    }
}
