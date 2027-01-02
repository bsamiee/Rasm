internal import AccessibilityControl
internal import AppKit
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Encoding
internal import Fixtures
internal import Foundation
internal import OrderedCollections
internal import Testing

@testable internal import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ElementID: ExpressibleByIntegerLiteral { init(integerLiteral value: Int) { self.init(rawValue: value) } }

// --- [FIXTURES] ------------------------------------------------------------------------

private let drawn = InstanceState.Window(owner: 501, number: 600, frame: CGRect(x: 0, y: 0, width: 900, height: 600), layer: 0, onScreen: true, presented: true)
private let popUp = InstanceState.Window(owner: 501, number: 601, frame: CGRect(x: 10, y: 30, width: 200, height: 120), layer: CGWindowLevelForKey(.popUpMenuWindow), onScreen: true, presented: true)

private func locatorReferences() -> (Locator) -> Int {
    var locators: OrderedSet<Locator> = []
    return { locator in locators.append(locator).index }
}

func element(
    _ id: ElementID, _ role: NSAccessibility.Role, _ values: [NSAccessibility.Attribute: AttributeValue<ElementID>] = [:], children: [ElementID]? = nil, frame: CGRect? = nil,
    actions: [NSAccessibility.Action] = [], window: CGWindowID? = drawn.number
) -> ElementSnapshot<ElementID> {
    let stated: [NSAccessibility.Attribute: AttributeValue<ElementID>?] = [
        .role: .text(value: role.rawValue), .children: children.map { .list(values: $0.map(AttributeValue<ElementID>.element(id:))) }, .position: frame.map { .point(value: $0.origin) },
        .size: frame.map { .size(value: $0.size) }
    ]
    let defaults: [NSAccessibility.Attribute: AttributeObservation<ElementID>] = [.subrole: .refused(.noValue), .containsProtectedContent: .value(.bool(value: false))]
    let merged = defaults.merging(values.merging(stated.compactMapValues(\.self)) { _, stated in stated }.mapValues(AttributeObservation<ElementID>.value)) { _, explicit in explicit }
    return ElementSnapshot(
        id: id, observations: merged.map { name, observation in ElementSnapshot.Field(name: name, observation: observation) },
        metadata: ElementMetadata(actions: .success(actions), window: window.map { .success($0) }))
}

private func interface(
    _ elements: [ElementSnapshot<ElementID>], roots: [ElementID] = [1], windows: [InstanceState.Window] = [], truncated: [ElementID] = [],
    bars: OrderedDictionary<ElementID, NSAccessibility.Attribute> = [:], anchors: [ElementID: AccessibilitySnapshot.Anchor] = [:], recognized: [CGWindowID: [RecognizedText]] = [:],
    account: [(name: String, owner: URL)] = [], ref intern: (Locator) -> Int = locatorReferences()
) -> InterfaceTree {
    InterfaceTree(
        AccessibilitySnapshot(
            asked: ContinuousClock().systemEpoch, sequence: 1, elements: elements, roots: roots, windows: windows, documents: [], regular: true, focused: nil, truncated: truncated, bars: bars,
            recognized: recognized, anchors: anchors), sequence: 1, locale: .testPOSIX, account: account, ref: intern)
}

// --- [TESTS] ---------------------------------------------------------------------------

struct InterfaceSnapshotTests {
    private static let replies: [(replies: [(asked: Int, isAnswered: Bool)], accepted: [Bool], isStalled: Bool)] = [
        ([(0, false)], [true], false), ([(0, false), (500, false)], [true, true], true), ([(0, false), (500, false), (1_000, true), (500, false)], [true, true, true, false], false),
        ([(20, false), (520, false), (10, true)], [true, true, false], true), ([(20, false), (520, false), (520, true)], [true, true, true], false), ([(20, true), (20, false)], [true, false], false)
    ]

    // --- [RESPONSE_STATUS]

    @Test(arguments: Self.replies) func theLatestQuestionDecidesWhetherAnApplicationIsSilent(replies: [(asked: Int, isAnswered: Bool)], accepted: [Bool], isStalled: Bool) {
        let started = ContinuousClock().systemEpoch
        var state = ApplicationSession.ReconciliationState()
        let taken = replies.map { asked, isAnswered in
            state.recordAccessibilityReply(isAnswered, asked: started.advanced(by: .milliseconds(asked)), checked: started.advanced(by: .milliseconds(asked + 500)))
        }
        expectNoDifference(taken, accepted)
        expectNoDifference(state.accessibilityStalled(after: .seconds(1)), isStalled)
    }

    // --- [DOCUMENTS]

    @Test func aSnapshotNamesTheDocumentsOfEveryWindowAndKeepsNoneInAnAddress() throws {
        let documents = [
            URL(filePath: "/tmp/work/draft.canvas", directoryHint: .notDirectory), URL(filePath: "/tmp/work/Blue Harbor.CANVAS", directoryHint: .notDirectory),
            try #require(URL(string: "https://example.com/Review.PDF")), URL(filePath: "/tmp/work/draft.canvas", directoryHint: .notDirectory)
        ]
        let windows = documents.enumerated().map { offset, url in
            element(ElementID(rawValue: offset + 1), .window, [.document: .url(value: url), .title: .text(value: "draft.canvas")], window: CGWindowID(offset + 1))
        }
        let containers = interface(windows, roots: windows.map(\.id)).containers
        let open = OrderedDictionary(uniqueKeysWithValues: containers.map { container in (container.ref, container) })
        let first = try #require(containers.first)
        let snapshot = try InterfaceSnapshot(first, in: open, build: nil, opener: nil, opened: .testEpoch, at: .testEpoch, locator: { _ in first.locator })
        let expected = ["/tmp/work/draft.canvas", "file:///tmp/work/draft.canvas", "/tmp/work/Blue Harbor.CANVAS", "file:///tmp/work/Blue%20Harbor.CANVAS", "https://example.com/Review.PDF"]
        expectNoDifference(containers.count, 4)
        expectNoDifference(snapshot.title, nil)
        expectNoDifference(Array(snapshot.documents), expected)
        expectNoDifference(Array(snapshot.documentExtensions), ["canvas", "pdf"])
        let written = try JSONValue(encoding: snapshot)
        expectNoDifference(written["documents"], .array(expected.map(JSONValue.string)))
        expectNoDifference(written["documentExtensions"], nil)
        expectNoDifference(try containers.filter { container in try container.locator.text().contains("work") }, [])
    }

    // --- [SNAPSHOT_CONTENT]

    @Test(arguments: [(NSAccessibility.Role.window, [Container.Kind.window]), (.application, [])]) func aRootIsAWindowUnlessItIsTheApplication(role: NSAccessibility.Role, kinds: [Container.Kind]) {
        expectNoDifference(interface([element(1, role, window: nil)]).containers.map(\.kind), kinds)
    }

    @Test func aDrawnMenuListsItsItemsWithoutTheirShortcuts() {
        func line(_ text: String, at imageFrame: CGRect, enabled: Bool, trailing: Bool = false) -> RecognizedText {
            RecognizedText(text: text, frame: imageFrame.offsetBy(dx: popUp.frame.minX, dy: popUp.frame.minY), imageFrame: imageFrame, enabled: enabled, trailing: trailing)
        }
        let lines: [RecognizedText] = [
            line("Edit", at: CGRect(x: 10, y: 5, width: 60, height: 18), enabled: false), line("Copy", at: CGRect(x: 10, y: 30, width: 60, height: 18), enabled: true),
            line("26C", at: CGRect(x: 170, y: 30, width: 30, height: 18), enabled: true, trailing: true), line("Paste Style", at: CGRect(x: 10, y: 55, width: 90, height: 18), enabled: false)
        ]
        let items = interface([], roots: [], windows: [popUp], recognized: [popUp.number: lines]).controls
        expectNoDifference(items.map(\.label), ["Edit", "Copy", "Paste Style"].map { text in Control.Label(text: text, source: .recognized) })
        expectNoDifference(items.map(\.enabled), [false, true, false])
    }

    @Test(arguments: [(NSAccessibility.Attribute.subrole, AttributeValue<ElementID>.text(value: NSAccessibility.Subrole.secureTextField.rawValue)), (.containsProtectedContent, .bool(value: true))])
    func protectedTextIsLeftOutAndItsLabelStays(attribute: NSAccessibility.Attribute, mark: AttributeValue<ElementID>) {
        let field = element(2, .textField, [attribute: mark, .title: .text(value: "Password"), .value: .text(value: "secret-123")])
        let controls = interface([element(1, .window, children: [2]), field]).controls
        expectNoDifference(controls.map(\.kind), [.text])
        expectNoDifference(controls.map(\.value), [nil])
        expectNoDifference(controls.map(\.label?.text), ["Password"])
    }

    @Test func aFilePanelNamesTheButtonsThatAnswerIt() throws {
        let buttons = [("NewFolder", "New Folder"), ("CancelButton", "Cancel"), ("OKButton", "Open")].enumerated().map { offset, button in
            element(ElementID(rawValue: offset + 2), .button, [.identifier: .text(value: button.0), .title: .text(value: button.1)], actions: [.press])
        }
        let panel = try #require(interface([element(1, .window, [.modal: .bool(value: true)], children: buttons.map(\.id))] + buttons).containers.first)
        let label = { (ref: Int?) in panel.controls.first { control in control.ref == ref }?.label?.text }
        expectNoDifference([label(panel.default), label(panel.cancel)], ["Open", "Cancel"])
    }

    // --- [ADDRESSES]

    @Test(arguments: [("Open for Jane Doe", false), ("Open for John Roe", true)]) func anAddressLeavesOutTheNameOfTheAccount(title: String, isStated: Bool) throws {
        let account = [(name: "Jane Doe", owner: URL(filePath: "/Users/jane", directoryHint: .isDirectory))]
        let window = try #require(interface([element(1, .window, [.title: .text(value: title)])], account: account).containers.first)
        let address = try window.locator.text()
        #expect(!address.contains("jane"))
        expectNoDifference(address.contains("john"), isStated)
    }

    @Test func eachAddressExtendsTheOneOfTheContainerItIsWrittenIn() throws {
        let tree = interface([
            element(1, .window, [.identifier: .text(value: "main")], children: [2]), element(2, .sheet, [.title: .text(value: "Confirm")], children: [3]),
            element(3, .button, [.title: .text(value: "Delete")], actions: [.press])
        ])
        let written = try JSONValue(encoding: tree)
        let nested = sequence(first: try #require(written["elements"]?.array?.first)) { $0["children"]?.array?.first }
        let steps = [
            #"{"key":{"identifier":{"value":"main"}},"role":"AXWindow"}"#, #"{"key":{"label":{"value":"confirm"}},"role":"AXSheet"}"#, #"{"key":{"label":{"value":"delete"}},"role":"AXButton"}"#
        ]
        expectNoDifference(nested.map { $0["locator"]?.string }, steps.indices.map { "[\(steps[...$0].joined(separator: ","))]" })
    }

    @Test func aSheetOfTheApplicationBelongsToItsWindowWhicheverOfThemIsRead() throws {
        let elements = [
            element(1, .application, window: nil), element(2, .window, [.identifier: .text(value: "main")], children: [3], window: 500),
            element(3, .sheet, [.parent: .element(id: 1), .window: .element(id: 2), .title: .text(value: "Details")], window: 501)
        ]
        let intern = locatorReferences()
        let (alone, both) = (interface(elements, roots: [3], ref: intern), interface(elements, roots: [2, 3], ref: intern))
        let sheets = [alone, both].compactMap { tree in tree.containers.first { container in container.kind == .sheet } }
        let window = try #require(both.containers.first { container in container.kind == .window })
        expectNoDifference(sheets.map(\.parent), [window.ref, window.ref])
        expectNoDifference(Set(sheets.map(\.ref)).count, 1)
    }

    @Test func aWindowKeepsItsAddressWhenItsTitlePassesToAnother() throws {
        let (page, intern) = (element(2, .webAreaRole), locatorReferences())
        let before = interface([element(1, .window, [.title: .text(value: "New Tab")], children: [2]), page], ref: intern)
        let window = try #require(before.containers.first)
        let after = interface(
            [element(1, .window, [.title: .text(value: "Wikipedia")], children: [2]), page, element(3, .window, [.title: .text(value: "New Tab")], window: 601)], roots: [1, 3],
            anchors: [1: AccessibilitySnapshot.Anchor(locator: window.locator, parent: nil, window: window.window, title: window.title)], ref: intern)
        expectNoDifference(after.containers.map(\.title), ["Wikipedia", nil, "New Tab"])
        expectNoDifference(after.containers.dropLast().map(\.ref), before.containers.map(\.ref))
        let other = try #require(after.containers.last)
        #expect(!before.containers.contains { $0.ref == other.ref })
    }

    @Test func aDrawnWindowKeepsItsAddressWithTheMenuBarReadBesideIt() throws {
        let intern = locatorReferences()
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

    @Test(arguments: [[ElementID](), [1]]) func aWindowReadInPartIsListedOnceAndOneNotReadAsADrawing(truncated: [ElementID]) {
        let tree = interface([element(1, .window, children: [2])], windows: [drawn], truncated: truncated)
        expectNoDifference(tree.containers.map(\.window), [drawn.number])
        expectNoDifference(tree.containers.map(\.truncated), [!truncated.isEmpty])
        expectNoDifference(tree.containers.map(\.opaque), [truncated.isEmpty])
    }

    @Test(arguments: [(1, [600]), (40, [nil, 600])] as [(CGFloat, [CGWindowID?])]) func aWindowWithoutANumberIsTheOneDrawnInItsPlace(offset: CGFloat, windows: [CGWindowID?]) {
        let window = element(1, .window, children: [2], frame: drawn.frame.offsetBy(dx: offset, dy: 0), window: nil)
        expectNoDifference(interface([window, element(2, .button, actions: [.press])], windows: [drawn]).containers.map(\.window), windows)
    }

    @Test(arguments: [([], [drawn.number: 1]), ([1], [:])] as [(Set<ElementID>, [CGWindowID: ElementID])]) func aWindowReadAsTheAncestorOfASheetHostsNoDrawing(
        unexpanded: Set<ElementID>, expected: [CGWindowID: ElementID]
    ) {
        var host = drawn
        host.container = 0
        let elements = [
            element(1, .window), element(2, .sheet, [.parent: .element(id: 1)], children: [3], frame: popUp.frame, window: 601),
            element(3, .button, [.title: .text(value: "Save")], actions: [.press], window: 601)
        ]
        let snapshot = AccessibilitySnapshot(
            asked: .now, sequence: 1, elements: elements, roots: [1, 2], windows: [host, popUp], documents: [], regular: true, focused: nil, truncated: [], bars: [:], full: [2], unexpanded: unexpanded
        )
        let (_, hosts, drawings) = snapshot.coverage(within: 2)
        expectNoDifference(hosts, expected)
        expectNoDifference(drawings.map(\.window.number), Array(expected.keys))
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

    @Test func menusReadTogetherKeepTheirItemsUnderTheirOwnOpeners() throws {
        let openers = ["File", "Edit"].enumerated().map { offset, title in
            AccessibilitySnapshot.Anchor(
                locator: Locator(steps: [.init(role: .element(.menuBarItem), key: .label(value: title)), .init(role: .element(.menu), key: .sole)]), parent: offset, window: nil, title: title)
        }
        let menus = [
            [element(1, .menu, children: [2], window: nil), element(2, .menuItem, [.title: .text(value: "Find")], window: nil)],
            [element(3, .menu, children: [4], window: nil), element(4, .menuItem, [.title: .text(value: "Find")], window: nil)]
        ]
        let alone = zip(menus, openers).flatMap { menu, opener in interface(menu, roots: [menu[0].id], anchors: [menu[0].id: opener]).controls }
        let together = interface(Array(menus.joined()), roots: [1, 3], anchors: [1: openers[0], 3: openers[1]]).controls
        expectNoDifference(together.map(\.locator), alone.map(\.locator))
        expectNoDifference(Set(together.map(\.ref)).count, 2)
    }

    // --- [CONTROLS]

    @Test func aControlStatesOnlyWhatDiffersFromItsDefault() throws {
        let button = element(
            2, .button, [.title: .text(value: "Delete"), .minValue: .integer(value: 0), .maxValue: .integer(value: 0), .required: .bool(value: false), .focused: .bool(value: false)], actions: [.press]
        )
        let written = try JSONValue(encoding: interface([element(1, .window, children: [2]), button]).controls)
        let fields = try #require(written.array).map { control in try #require(control.object).keys.sorted() }
        expectNoDifference(fields, [["kind", "label", "locator", "ref"]])
    }

    @Test(arguments: [
        (element(2, .button, [.title: .text(value: "Cancel")], actions: [.press]), [Control.Kind.action], ["Cancel"]),
        (element(2, .textField, [.title: .text(value: "Width"), .value: .text(value: "12 px")]), [.measure], ["Width"]),
        (element(2, .textField, [.subrole: .text(value: NSAccessibility.Subrole.searchField.rawValue), .title: .text(value: "Search"), .value: .text(value: "1PASS")]), [.text], ["Search"]),
        (element(2, .staticText, [.value: .text(value: "Connected")], frame: CGRect(x: 10, y: 10, width: 80, height: 16)), [.label], ["Connected"]),
        (element(2, .staticText, [.value: .text(value: "   ")], frame: CGRect(x: 10, y: 10, width: 80, height: 16)), [], []),
        (element(2, .row, [.filename: .text(value: "finder-test.txt")]), [.row], ["finder-test.txt"])
    ]) func anElementIsListedAsWhatAPersonTakesItFor(shown: ElementSnapshot<ElementID>, kinds: [Control.Kind], labels: [String]) {
        let controls = interface([element(1, .window, children: [2]), shown]).controls
        expectNoDifference(controls.map(\.kind), kinds)
        expectNoDifference(controls.compactMap(\.label?.text), labels)
    }

    @Test(arguments: [(.real(value: 0.5), "Medium"), (.text(value: "Medium"), nil)] as [(AttributeValue<ElementID>, String?)]) func aSliderStatesADescriptionItsValueDoesNotSay(
        value: AttributeValue<ElementID>, description: String?
    ) {
        let slider = element(2, .slider, [.value: value, .valueDescription: .text(value: "Medium"), .orientation: .text(value: NSAccessibility.OrientationValue.horizontal.rawValue)])
        let controls = interface([element(1, .window, children: [2]), slider]).controls
        expectNoDifference(controls.map(\.valueDescription), [description])
        expectNoDifference(controls.map(\.orientation), [.horizontal])
    }

    @Test(arguments: [(0, nil), (3, AccessibilityControl::TextRange(location: 2, length: 3))] as [(Int, AccessibilityControl::TextRange?)]) func aFieldComposesOnlyOverMarkedCharacters(
        length: Int, composing: AccessibilityControl::TextRange?
    ) {
        let field = element(2, .textField, [.value: .text(value: "ab\u{304B}\u{306A}\u{306E}"), .textInputMarkedRangeAttribute: .range(location: 2, length: length)])
        expectNoDifference(interface([element(1, .window, children: [2]), field]).controls.map(\.composing), [composing])
    }

    @Test func aPictureIsNamedByTheDescriptionInsideItsFileBeforeItsFileName() {
        let picture = element(1, .image, [.embeddedImageDescriptionAttribute: .text(value: "Harbor at dusk"), .filename: .text(value: "IMG_0412.jpg")])
        expectNoDifference(picture.label(recognized: nil)?.text, "Harbor at dusk")
    }

    @Test func theArrowsOfAScrollBarAreNotListed() {
        let tree = interface([
            element(1, .window, children: [2, 4]), element(2, .scrollBar, children: [3]), element(3, .button, [.title: .text(value: "increment arrow")], actions: [.press]),
            element(4, .button, [.title: .text(value: "Open")], actions: [.press])
        ])
        expectNoDifference(tree.controls.map(\.label?.text), ["Open"])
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
        expectNoDifference(tree.controls.map(\.label?.text), ["Help", nil, "Designed by"])
        expectNoDifference(tree.containers.map(\.text), [[], ["Designed by"]])
    }

    @Test(arguments: [(100, 40), (290, 10), (300, nil)] as [(CGFloat, CGFloat?)]) func aFrameEndsWhereItsScrollAreaDoes(top: CGFloat, height: CGFloat?) {
        let tree = interface([
            element(1, .window, children: [2]), element(2, .scrollArea, children: [3], frame: CGRect(x: 0, y: 0, width: 400, height: 300)),
            element(3, .link, frame: CGRect(x: 100, y: top, width: 80, height: 40))
        ])
        expectNoDifference(tree.controls.map(\.frame), [height.map { height in CGRect(x: 100, y: top, width: 80, height: height) }])
    }

    @Test(arguments: [(false, 0, 16, "First line alpha\nSecond line delta!"), (true, 0, 16, "First line alpha"), (false, 17, 18, "Second line delta!")]) func aTextAreaThatScrollsGivesTheTextOnScreen(
        scrollable: Bool, location: Int, length: Int, shown: String
    ) {
        let area = element(1, .textArea, [.value: .text(value: "First line alpha\nSecond line delta!"), .visibleCharacterRange: .range(location: location, length: length)])
        expectNoDifference(area.visibleValue(scrollable: scrollable), .text(value: shown))
    }
}
