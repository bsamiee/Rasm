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
        let children: [Node]?
    }

    let elements: [Node]
}

private let drawn = InstanceState.Window(owner: 501, number: 600, frame: CGRect(x: 0, y: 0, width: 900, height: 600), layer: 0, onScreen: true, presented: true)
private let popUp = InstanceState.Window(owner: 501, number: 601, frame: CGRect(x: 10, y: 30, width: 200, height: 120), layer: CGWindowLevelForKey(.popUpMenuWindow), onScreen: true, presented: true)

// --- [OPERATIONS] ----------------------------------------------------------------------

private func element(
    _ id: ElementID, _ role: NSAccessibility.Role, _ values: [NSAccessibility.Attribute: AttributeValue<ElementID>] = [:], children: [ElementID] = [], frame: CGRect? = nil,
    actions: [NSAccessibility.Action] = [], window: CGWindowID? = 600
) -> AccessibilityElement<ElementID> {
    let stated: [NSAccessibility.Attribute: AttributeValue<ElementID>?] = [
        .role: .text(value: role.rawValue), .children: children.isEmpty ? nil : .list(values: children.map(AttributeValue<ElementID>.element(id:))),
        .position: frame.map { frame in AttributeValue<ElementID>.point(value: frame.origin) }, .size: frame.map { frame in AttributeValue<ElementID>.size(value: frame.size) }
    ]
    return AccessibilityElement<ElementID>(id: id, values: values.merging(stated.compactMapValues(\.self)) { _, stated in stated }, actions: actions, window: window)
}

private func interface(
    _ elements: [AccessibilityElement<ElementID>], roots: [ElementID] = [1], windows: [InstanceState.Window] = [], truncated: [ElementID] = [],
    bars: OrderedDictionary<ElementID, NSAccessibility.Attribute> = [:], anchors: [ElementID: AccessibilitySnapshot.Anchor] = [:], ref intern: (Locator) -> Int = LocatorTable().intern
) -> InterfaceTree {
    InterfaceTree(
        AccessibilitySnapshot(elements: elements, roots: roots, windows: windows, documents: [], regular: true, focused: nil, truncated: truncated, bars: bars, anchors: anchors), sequence: 1,
        ref: intern)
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

    // --- [ADDRESSES]

    @Test func eachAddressExtendsTheOneOfTheContainerItIsWrittenIn() throws {
        let tree = interface([
            element(1, .window, [.identifier: .text(value: "main")], children: [2]), element(2, .sheet, [.title: .text(value: "Confirm")], children: [3]),
            element(3, .button, [.title: .text(value: "Delete")], actions: [.press])
        ])
        let written = try JSONDecoder().decode(RenderedTree.self, from: JSONEncoder().encode(tree))
        let nested = Array(sequence(first: try #require(written.elements.first)) { node in node.children?.first })
        let steps = [
            #"{"key":{"identifier":{"value":"main"}},"role":"AXWindow"}"#, #"{"key":{"label":{"value":"confirm"}},"role":"AXSheet"}"#, #"{"key":{"label":{"value":"delete"}},"role":"AXButton"}"#
        ]
        expectNoDifference(nested.map(\.locator), (1...3).map { depth in "[\(steps.prefix(depth).joined(separator: ","))]" })
    }

    @Test func aSheetOfTheApplicationBelongsToItsWindowWhicheverOfThemIsRead() throws {
        let elements = [
            element(1, .application, window: nil), element(2, .window, [.identifier: .text(value: "main")], children: [3], window: 500),
            element(3, .sheet, [.parent: .element(id: 1), .window: .element(id: 2), .title: .text(value: "Details")], window: 501)
        ]
        let intern = LocatorTable().intern
        let (alone, both) = (interface(elements, roots: [3], ref: intern), interface(elements, roots: [2, 3], ref: intern))
        let sheets = [alone, both].compactMap { tree in tree.containers.first { container in container.kind == .sheet } }
        let window = try #require(both.containers.first { container in container.kind == .window })
        expectNoDifference(sheets.map(\.parent), [window.ref, window.ref])
        expectNoDifference(Set(sheets.map(\.ref)).count, 1)
    }

    @Test func aWindowKeepsItsAddressWhenItsTitlePassesToAnother() throws {
        let (page, intern) = (element(2, .webAreaRole), LocatorTable().intern)
        let before = interface([element(1, .window, [.title: .text(value: "New Tab")], children: [2]), page], ref: intern)
        let window = try #require(before.containers.first)
        let after = interface(
            [element(1, .window, [.title: .text(value: "Wikipedia")], children: [2]), page, element(3, .window, [.title: .text(value: "New Tab")], window: 601)], roots: [1, 3],
            anchors: [1: AccessibilitySnapshot.Anchor(locator: window.locator, parent: nil, window: window.window, title: window.title)], ref: intern)
        expectNoDifference(after.containers.map(\.title), ["Wikipedia", nil, "New Tab"])
        expectNoDifference(after.containers.dropLast().map(\.ref), before.containers.map(\.ref))
        let other = try #require(after.containers.last)
        #expect(!before.containers.map(\.ref).contains(other.ref))
    }

    @Test func aDrawnWindowKeepsItsAddressWithTheMenuBarReadBesideIt() throws {
        let intern = LocatorTable().intern
        let alone = interface([], roots: [], windows: [drawn], ref: intern)
        let beside = interface([element(1, .menuBar, window: nil)], windows: [drawn], bars: [1: .menuBar], ref: intern)
        expectNoDifference(beside.containers.map(\.kind), [.menuBar, .window])
        expectNoDifference(beside.containers.last?.ref, try #require(alone.containers.first).ref)
    }

    // --- [CONTAINERS]

    @Test func aSheetAsksForItsAnswerAndItsWindowDoesNot() {
        let tree = interface([element(1, .window, children: [2]), element(2, .sheet, frame: CGRect(x: 40, y: 60, width: 300, height: 140), window: 601)])
        expectNoDifference(tree.containers.map(\.modal), [false, true])
        expectNoDifference(tree.containers.map(\.prompting), [false, true])
    }

    @Test(arguments: [true, false]) func aWindowReadInPartIsListedOnceAndOneNotReadAsADrawing(isRead: Bool) {
        let tree = interface([element(1, .window, children: [2])], windows: [drawn], truncated: isRead ? [1] : [])
        expectNoDifference(tree.containers.map(\.window), [600])
        expectNoDifference(tree.containers.map(\.truncated), [isRead])
        expectNoDifference(tree.containers.map(\.opaque), [!isRead])
    }

    @Test(arguments: [(1, [600]), (40, [nil, 600])] as [(CGFloat, [CGWindowID?])]) func aWindowWithoutANumberIsTheOneDrawnInItsPlace(offset: CGFloat, windows: [CGWindowID?]) {
        let window = element(1, .window, children: [2], frame: drawn.frame.offsetBy(dx: offset, dy: 0), window: nil)
        expectNoDifference(interface([window, element(2, .button, actions: [.press])], windows: [drawn]).containers.map(\.window), windows)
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

    @Test(arguments: [([drawn], true), ([drawn, popUp], false)]) func aMenuIsOpenOnceDrawnAndTitledByWhatOpensIt(windows: [InstanceState.Window], closed: Bool) throws {
        let opener = AccessibilitySnapshot.Anchor(locator: Locator(steps: [.init(role: .element(.menu), key: .sole)]), parent: 0, window: nil, title: "File")
        let tree = interface(
            [
                element(1, .menu, [.title: .text(value: "MainMenu")], children: [2], frame: popUp.frame, window: nil),
                element(2, .menuItem, [.title: .text(value: "New")], actions: [.press], window: nil)
            ], windows: windows, anchors: [1: opener])
        let menu = try #require(tree.containers.first { container in container.kind == .menu })
        expectNoDifference(menu.title, "File")
        expectNoDifference(menu.closed, closed)
    }

    // --- [CONTROLS]

    @Test func aControlStatesOnlyWhatDiffersFromItsDefault() throws {
        let button = element(
            2, .button, [.title: .text(value: "Delete"), .minValue: .integer(value: 0), .maxValue: .integer(value: 0), .required: .bool(value: false), .focused: .bool(value: false)], actions: [.press]
        )
        let written = try JSONDecoder().decode([[String: JSONValue]].self, from: JSONEncoder().encode(interface([element(1, .window, children: [2]), button]).controls))
        expectNoDifference(written.map { fields in Set(fields.keys) }, [["ref", "locator", "kind", "label"]])
    }

    @Test(
        arguments: [
            (element(2, .button, [.title: .text(value: "Cancel")], actions: [.press]), .action, "Cancel"),
            (element(2, .textField, [.title: .text(value: "Width"), .value: .text(value: "12 px")]), .measure, "Width"),
            (element(2, .textField, [.subrole: .text(value: NSAccessibility.Subrole.searchField.rawValue), .title: .text(value: "Search"), .value: .text(value: "1PASS")]), .text, "Search"),
            (element(2, .staticText, [.value: .text(value: "Connected")], frame: CGRect(x: 10, y: 10, width: 80, height: 16)), .label, "Connected"),
            (element(2, .staticText, [.value: .text(value: "   ")], frame: CGRect(x: 10, y: 10, width: 80, height: 16)), nil, nil),
            (element(2, .row, [.filename: .text(value: "finder-test.txt")]), .row, "finder-test.txt")
        ] as [(AccessibilityElement<ElementID>, Control.Kind?, String?)]) func anElementIsListedAsWhatAPersonTakesItFor(shown: AccessibilityElement<ElementID>, kind: Control.Kind?, label: String?)
    {
        let controls = interface([element(1, .window, children: [2]), shown]).controls
        expectNoDifference(controls.map(\.kind), [kind].compactMap(\.self))
        expectNoDifference(controls.compactMap { control in control.label?.text }, [label].compactMap(\.self))
    }

    @Test func theArrowsOfAScrollBarAreNotListed() {
        let tree = interface([
            element(1, .window, children: [2, 4]), element(2, .scrollBar, children: [3]), element(3, .button, [.title: .text(value: "increment arrow")], actions: [.press]),
            element(4, .button, [.title: .text(value: "Open")], actions: [.press])
        ])
        expectNoDifference(tree.controls.map { control in control.label?.text }, ["Open"])
    }

    @Test func aRowTakesItsNameFromItsTitleWhichIsNotListedAgain() {
        let tree = interface([
            element(1, .window, children: [2]), element(2, .list, children: [3]), element(3, .group, [.titleUIElement: .element(id: 4)], children: [4]),
            element(4, .textField, [.value: .text(value: "finder-test.txt")])
        ])
        expectNoDifference(tree.controls.map(\.kind), [.collection, .row])
        expectNoDifference(tree.controls.last?.label?.text, "finder-test.txt")
    }

    @Test func aPageKeepsItsWordsAsTextAndThoseOfALinkInItsLink() {
        let line = CGRect(x: 10, y: 10, width: 90, height: 16)
        let tree = interface([
            element(1, .window, children: [2]), element(2, .webAreaRole, children: [3, 5]), element(3, .link, children: [4]), element(4, .staticText, [.value: .text(value: "Help")], frame: line),
            element(5, .table, children: [6]), element(6, .row, children: [7]), element(7, .staticText, [.value: .text(value: "Designed by")], frame: line)
        ])
        expectNoDifference(tree.controls.map(\.kind), [.action, .collection, .row])
        expectNoDifference(tree.controls.map { control in control.label?.text }, ["Help", nil, "Designed by"])
        expectNoDifference(tree.containers.map(\.text), [[], ["Designed by"]])
    }

    @Test(arguments: [(100, 40), (290, 10), (300, nil)] as [(CGFloat, CGFloat?)]) func aFrameEndsWhereItsScrollAreaDoes(top: CGFloat, height: CGFloat?) {
        let tree = interface([
            element(1, .window, children: [2]), element(2, .scrollArea, children: [3], frame: CGRect(x: 0, y: 0, width: 400, height: 300)),
            element(3, .link, frame: CGRect(x: 100, y: top, width: 80, height: 40))
        ])
        expectNoDifference(tree.controls.map { control in control.frame }, [height.map { height in CGRect(x: 100, y: top, width: 80, height: height) }])
    }

    @Test(arguments: [(false, 0, 16, "First line alpha\nSecond line delta!"), (true, 0, 16, "First line alpha"), (false, 17, 18, "Second line delta!")]) func aTextAreaThatScrollsGivesTheTextOnScreen(
        scrollable: Bool, location: Int, length: Int, shown: String
    ) {
        let area = element(1, .textArea, [.value: .text(value: "First line alpha\nSecond line delta!"), .visibleCharacterRange: .range(location: location, length: length)])
        expectNoDifference(area.visibleValue(scrollable: scrollable), .text(value: shown))
    }
}
