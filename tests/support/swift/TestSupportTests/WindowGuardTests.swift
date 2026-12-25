internal import AppKit
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@MainActor @Test(.windowGuard) func aWindowOnItsWayToTheDesktopFailsItsTestAndStaysAway() {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    withKnownIssue { window.orderFrontRegardless() }
    withKnownIssue { window.makeKeyAndOrderFront(nil) }
    #expect(!window.isVisible)
}
