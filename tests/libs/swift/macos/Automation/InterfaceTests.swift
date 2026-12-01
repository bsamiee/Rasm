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
}
