internal import AppKit
internal import ObjectiveC
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public struct WindowGuard: SuiteTrait, TestTrait, TestScoping {
    @MainActor private static let installed: Void = {
        let windows = [
            #selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.orderFront(_:)), #selector(NSWindow.orderFrontRegardless), #selector(NSWindow.makeKey), #selector(NSWindow.makeMain)
        ]
        let applications = [#selector(NSApplication.activate as (NSApplication) -> () -> Void), #selector(NSApplication.activate(ignoringOtherApps:)), #selector(NSApplication.runModal(for:))]
        let running = [#selector(NSRunningApplication.activate(options:)), #selector(NSRunningApplication.activate(from:options:))]
        let refused: [(AnyClass, [Selector])] = [
            (NSWindow.self, windows), (NSPanel.self, windows), (NSApplication.self, applications), (NSRunningApplication.self, running), (NSAlert.self, [#selector(NSAlert.runModal)]),
            (NSSavePanel.self, [#selector(NSSavePanel.runModal)])
        ]
        refused.forEach { owner, selectors in selectors.forEach { selector in refuse(selector, of: owner) } }
    }()

    public var isRecursive: Bool { true }

    public func provideScope(for _: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        await MainActor.run { Self.installed }
        try await body()
    }

    @MainActor private static func refuse(_ selector: Selector, of owner: AnyClass) {
        unsafe class_getInstanceMethod(owner, selector).map { method in
            let original = unsafe unsafeBitCast(method_getImplementation(method), to: (@convention(c) (AnyObject, Selector, AnyObject?) -> Int).self)
            let answer: @convention(block) (AnyObject, AnyObject?) -> Int = { receiver, argument in
                switch receiver {
                case is OffscreenWindow: return original(receiver, selector, argument)
                default:
                    Issue.record("\(selector) on \(type(of: receiver)) would reach the desktop")
                    return 0
                }
            }
            unsafe method_setImplementation(method, imp_implementationWithBlock(answer))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == WindowGuard { public static var windowGuard: Self { Self() } }
