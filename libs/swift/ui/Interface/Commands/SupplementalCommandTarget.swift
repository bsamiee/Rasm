internal import Algorithms
internal import AppKit
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private final class SupplementalCommandTarget: NSResponder {
    struct Registration {
        weak var view: NSView?
        weak var center: CommandCenter?
        let overlayID: Overlay.Presentation.ID?
        let depth: Int
        let resolve: @MainActor (Selector, Any?) -> AnyObject?
    }

    private static let windows = WindowRegistry<SupplementalCommandTarget>()

    private weak var window: NSWindow?
    var registrations: OrderedDictionary<ObjectIdentifier, Registration> = [:]
    private var isResolving = false

    private init(window: NSWindow) {
        self.window = window
        super.init()
        unsafe nextResponder = window.nextResponder
        unsafe window.nextResponder = self
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit {
        let predecessor = window.flatMap { sequence(first: $0 as NSResponder) { unsafe $0.nextResponder }.first { (unsafe $0.nextResponder) === self } }
        unsafe predecessor?.nextResponder = nextResponder
    }

    static func mounted(in window: NSWindow) -> SupplementalCommandTarget { windows.value(for: window, creating: Self.init(window:)) }

    override func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? { resolveTarget(for: action, sender: sender) ?? super.supplementalTarget(forAction: action, sender: sender) }

    private func resolveTarget(for action: Selector, sender: Any?) -> (any NSObjectProtocol)? {
        switch window {
        case let window? where !isResolving:
            isResolving = true
            defer { isResolving = false }
            let responderBounds = FocusRestoreStack.unwrapResponder(window.firstResponder)?.commandFrame(in: window).flatMap { $0.isEmpty ? nil : $0 }
            let candidates = registrations.values.enumerated().compactMap { index, registration -> (registration: Registration, rank: (Int, CGFloat, Int, Int))? in
                switch registration.view?.commandFrame(in: window) {
                case let frame? where registration.center?.allowsWindowRoute(overlay: registration.overlayID) != false:
                    let containsResponder = responderBounds.map { !frame.isEmpty && frame.contains($0) } ?? false
                    let area = frame.isEmpty ? CGFloat.greatestFiniteMagnitude : frame.width * frame.height
                    return (registration, (containsResponder ? 1 : 0, -area, registration.depth, index))
                default: return nil
                }
            }.sorted { left, right in left.rank > right.rank }
            return candidates.firstNonNil { candidate -> (any NSObjectProtocol)? in
                switch candidate.registration.resolve(action, sender) as? any NSObjectProtocol {
                case let target? where target.responds(to: action): target
                default: nil
                }
            }
        default: return nil
        }
    }
}

@MainActor private final class SupplementalAttachment {
    private var target: SupplementalCommandTarget?

    isolated deinit { target?.registrations[ObjectIdentifier(self)] = nil }

    func attach(_ view: NSView, to window: NSWindow?, as registration: SupplementalCommandTarget.Registration) {
        let id = ObjectIdentifier(self)
        switch window.map(SupplementalCommandTarget.mounted(in:)) {
        case let next?:
            (next === target ? nil : target)?.registrations[id] = nil
            next.registrations[id] = registration
            target = next
        case nil where target?.registrations[id]?.view === view: target.take()?.registrations[id] = nil
        case nil: ()
        }
    }
}

private struct SupplementalTargetScope: ViewModifier {
    let resolve: @MainActor (Selector, Any?) -> AnyObject?

    @Environment(\.commandCenter) private var center
    @Environment(\.commandScopeDepth) private var scopeDepth
    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.overlayPresentation) private var overlayPresentation

    @State private var attachment = SupplementalAttachment()

    func body(content: Content) -> some View {
        let overlayID = overlays?.parent(overlayPresentation)
        content.windowAnchor { [attachment, center, scopeDepth, resolve] view, window in
            attachment.attach(view, to: scopeDepth == nil ? nil : window, as: .init(view: view, center: center, overlayID: overlayID, depth: scopeDepth ?? 0, resolve: resolve))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSView {
    func commandFrame(in window: NSWindow?) -> CGRect? { window.flatMap { window in (unsafe self.window) === window && !isHiddenOrHasHiddenAncestor ? convert(visibleRect, to: nil) : nil } }
}

extension View { public func supplementalCommandTarget(_ resolve: @escaping @MainActor (Selector, Any?) -> AnyObject?) -> some View { modifier(SupplementalTargetScope(resolve: resolve)) } }
