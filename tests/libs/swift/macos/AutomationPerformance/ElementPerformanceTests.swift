import AppKit
import ApplicationServices
import XCTest

@testable import Automation

// --- [CONSTANTS] -----------------------------------------------------------------------

private let settings: String = "com.apple.systempreferences"

// --- [OPERATIONS] ----------------------------------------------------------------------

final class ElementPerformanceTests: XCTestCase {
    private static func walk(_ element: AXUIElement) throws -> [AXUIElement] {
        try [element] + element.elements(.children).flatMap(Self.walk)
    }

    func testElementReadsEveryElementOfTheSystemSettingsWindow() throws {
        let application: NSRunningApplication = try XCTUnwrap(NSRunningApplication.runningApplications(withBundleIdentifier: settings).first, "System Settings runs with a window open")
        let window: AXUIElement = try XCTUnwrap(AXUIElementCreateApplication(application.processIdentifier).elements(.windows).first)
        let tree: [AXUIElement] = try Self.walk(window)
        benchmark([]) {
            let failures: [ApplicationFailure] = tree.compactMap { (element: AXUIElement) -> ApplicationFailure? in
                do throws(ApplicationFailure) {
                    _ = try element.element()
                    return nil
                } catch {
                    return error
                }
            }
            XCTAssertEqual(failures, [])
        }
    }
}
