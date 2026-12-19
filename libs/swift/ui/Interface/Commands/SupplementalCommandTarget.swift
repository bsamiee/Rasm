internal import Algorithms
internal import AppKit
internal import OrderedCollections
public import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

extension NSView {
    func commandFrame(in window: NSWindow?) -> CGRect? { window.flatMap { window in (unsafe self.window) === window && !isHiddenOrHasHiddenAncestor ? convert(visibleRect, to: nil) : nil } }
}

@MainActor private final class SupplementalCommandTarget: NSResponder {
    struct Registration {
        weak var view: NSView?
        weak var center: CommandCenter?
        let overlayID: UUID?
        let depth: Int
        let resolve: @MainActor (Selector, Any?) -> AnyObject?
    }

    private static let windows = NSMapTable<NSWindow, SupplementalCommandTarget>.weakToWeakObjects()

    private weak var window: NSWindow?
    private var registrations: OrderedDictionary<ObjectIdentifier, Registration> = [:]
    private var observation: WindowObservation?
    private var isResolving = false

    private init(window: NSWindow) {
        self.window = window
        super.init()
        observation = WindowObservation(for: window) { [weak self] event, _ in
            switch event {
            case .willClose: self?.close()
            default: break
            }
        }
    }

    required init?(coder _: NSCoder) { nil }

    isolated deinit { close() }

    static func mounted(in window: NSWindow) -> SupplementalCommandTarget {
        Self.windows.object(forKey: window)
            ?? {
                let host = SupplementalCommandTarget(window: window)
                Self.windows.setObject(host, forKey: window)
                return host
            }()
    }

    func register(_ registration: Registration) {
        registration.view.map { view in
            registrations[ObjectIdentifier(view)] = registration
            window.map(install(in:))
        }
    }

    func unregister(_ view: NSView) {
        registrations.removeValue(forKey: ObjectIdentifier(view))
        (registrations.isEmpty ? close : nil)?()
    }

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

    private func predecessor(in window: NSWindow) -> NSResponder? { sequence(first: window as NSResponder) { unsafe $0.nextResponder }.first { (unsafe $0.nextResponder) === self } }

    private func install(in window: NSWindow) {
        let insertion = predecessor(in: window) == nil ? window : nil
        insertion.map { window in
            unsafe nextResponder = window.nextResponder
            unsafe window.nextResponder = self
        }
    }

    private func close() {
        window.map { window in
            unsafe predecessor(in: window)?.nextResponder = nextResponder
            (Self.windows.object(forKey: window) === self ? window : nil).map(Self.windows.removeObject(forKey:))
        }
        unsafe nextResponder = nil
        window = nil
        observation = nil
        registrations.removeAll()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func supplementalCommandTarget(_ resolve: @escaping @MainActor (Selector, Any?) -> AnyObject?) -> some View {
        background { SupplementalTargetProbe(resolve: resolve).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SupplementalTargetProbe: NSViewRepresentable {
    let resolve: @MainActor (Selector, Any?) -> AnyObject?
    @Environment(\.commandCenter) private var center
    @Environment(\.commandScopeDepth) private var scopeDepth
    @Environment(OverlayController.self) private var overlays: OverlayController?
    @Environment(\.overlayContext) private var overlayContext

    func makeNSView(context _: Context) -> Probe { Probe(frame: .zero) }

    func updateNSView(_ view: Probe, context _: Context) {
        let overlayID = overlayContext?.parentID(for: overlays)
        view.configure(scopeDepth.map { depth in .init(view: view, center: center, overlayID: overlayID, depth: depth, resolve: resolve) })
    }

    static func dismantleNSView(_ view: Probe, coordinator _: Void) { view.configure(nil) }

    final class Probe: NSView {
        private var target: SupplementalCommandTarget?
        private var registration: SupplementalCommandTarget.Registration?

        isolated deinit { target?.unregister(self) }

        override func hitTest(_: NSPoint) -> NSView? { nil }

        func configure(_ registration: SupplementalCommandTarget.Registration?) {
            self.registration = registration
            updateTarget()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateTarget()
        }

        private func updateTarget() {
            let proposed = registration.flatMap { _ in (unsafe window).map(SupplementalCommandTarget.mounted(in:)) }
            (target === proposed ? nil : target)?.unregister(self)
            target = proposed
            registration.map { proposed?.register($0) }
        }
    }
}
