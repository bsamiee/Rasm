import AppKit
import CustomDump
import Testing

@testable import Automation

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct InterfaceTests {
    @Test
    func applicationRootDoesNotBecomeAWindow() {
        let application = Element(id: 1, facts: [.role: .text(value: NSAccessibility.Role.application.rawValue)], actions: [], window: nil)
        let window = Element(id: 2, facts: [.role: .text(value: NSAccessibility.Role.window.rawValue)], actions: [], window: nil)
        let hierarchy = Hierarchy(elements: [application, window], roots: [application.id, window.id], windows: [], documents: [], regular: true, focused: nil, truncated: [], extras: nil)

        let appKind: Container.Kind? = Container.Kind(application, root: true, in: hierarchy)
        let windowKind: Container.Kind? = Container.Kind(window, root: true, in: hierarchy)
        expectNoDifference(appKind, nil)
        expectNoDifference(windowKind, .window)
    }

    @Test
    func labelsEachItemOfADrawnMenuFromItsRecognizedLineUnderTheHeadingAboveIt() throws {
        let listed = #"{"kCGWindowOwnerPID":501,"kCGWindowNumber":61,"kCGWindowLayer":101,"kCGWindowBounds":{"X":300,"Y":120,"Width":220,"Height":90},"kCGWindowIsOnscreen":true}"#
        let host: [String: Any] = try #require(try JSONSerialization.jsonObject(with: Data(listed.utf8)) as? [String: Any])
        let menu: InstanceState.Window = try #require(InstanceState.Window(row: host))
        let lines: [RecognizedLine] = [
            RecognizedLine(text: "Edit", frame: CGRect(x: 310, y: 125, width: 60, height: 18), keyEquivalentTranscript: nil, isTitle: true, enabled: true),
            RecognizedLine(text: "Copy", frame: CGRect(x: 310, y: 150, width: 60, height: 18), keyEquivalentTranscript: "⌘C", isTitle: false, enabled: true),
            RecognizedLine(text: "Paste Style", frame: CGRect(x: 310, y: 175, width: 90, height: 18), keyEquivalentTranscript: nil, isTitle: false, enabled: false),
        ]
        let hierarchy = Hierarchy(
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
        let model = InterfaceModel(hierarchy, sequence: 0) { (locator: Locator) -> Int in
            interned.append(locator)
            return interned.count - 1
        }
        let items: [Control] = model.containers.flatMap(\.controls).filter { (control: Control) -> Bool in control.kind == .item }
        expectNoDifference(items.map(\.label), [Control.Label(text: "Copy", source: .recognized), Control.Label(text: "Paste Style", source: .recognized)])
        expectNoDifference(items.map(\.keyEquivalent), ["⌘C", nil])
        expectNoDifference(items.map(\.section), ["Edit", "Edit"])
        expectNoDifference(items.map(\.enabled), [true, false])
    }
}
