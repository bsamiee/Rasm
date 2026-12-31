public import AppKit
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) @MainActor public struct PanelHost {
    public static let live = Self(
        activateApplication: {
            let previous = NSWorkspace.shared.frontmostApplication
            NSApp.activate()
            return previous
        },
        returnActivation: { application in
            NSApp.yieldActivation(to: application)
            _ = application.activate(from: .current)
        },
        present: { panel, profile in
            switch profile.keyFocus {
            case .whenShown: panel?.makeKeyAndOrderFront(nil)
            case .whenNeeded, .never: panel?.orderFrontRegardless()
            }
        }, dismiss: { panel in panel?.orderOut(nil) })

    public static let headless = Self(offscreen: .detached)

    public var offscreen: WindowState? = nil
    public var makeWindow: @MainActor (PanelProfile) -> SurfacePanelWindow = { SurfacePanelWindow(contentRect: .zero, styleMask: $0.styleMask, backing: .buffered, defer: false) }
    public var bindSpace: @MainActor (SurfacePanelWindow) -> Void = { _ in }
    public var activateApplication: @MainActor () -> NSRunningApplication? = { nil }
    public var returnActivation: @MainActor (NSRunningApplication) -> Void = { _ in }
    public var present: @MainActor (SurfacePanelWindow?, PanelProfile) -> Void = { _, _ in }
    public var dismiss: @MainActor (SurfacePanelWindow?) -> Void = { _ in }
    public var answer: (@MainActor (NSAlert) async -> NSApplication.ModalResponse)? = nil
}

@MainActor public struct DismissPanelAction {
    let perform: @MainActor ((@MainActor () -> Void)?) -> Void

    public func callAsFunction(then next: (@MainActor () -> Void)? = nil) { perform(next) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var panelAvailableSize: CGSize?
    @Entry public var panelPin: Binding<Bool>?
    @Entry public var panelPresentation: Binding<Bool>?
    @Entry public var dismissPanel: DismissPanelAction?
}
