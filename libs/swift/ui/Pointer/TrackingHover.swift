public import AppKit
public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct TrackingHoverOptions: OptionSet, Hashable, Sendable {
    public static let activeAlways = Self(rawValue: 1 << 0)
    public static let activeInKeyWindow = Self(rawValue: 1 << 1)
    public static let activeInActiveApp = Self(rawValue: 1 << 2)
    public static let inVisibleRect = Self(rawValue: 1 << 3)
    public static let assumeInside = Self(rawValue: 1 << 4)
    public static let `default`: Self = [.activeAlways, .inVisibleRect]

    private static let activityMapping: [(option: Self, appKit: NSTrackingArea.Options)] = [
        (.activeAlways, .activeAlways),
        (.activeInKeyWindow, .activeInKeyWindow),
        (.activeInActiveApp, .activeInActiveApp),
    ]

    private static let flagMapping: [(option: Self, appKit: NSTrackingArea.Options)] = [
        (.inVisibleRect, .inVisibleRect),
        (.assumeInside, .assumeInside),
    ]

    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public var appKitOptions: NSTrackingArea.Options {
        let activity = Self.activityMapping.first { entry in contains(entry.option) }?.appKit ?? .activeAlways
        let flags = Self.flagMapping.compactMap { entry in contains(entry.option) ? entry.appKit : nil }
        return NSTrackingArea.Options([.mouseEnteredAndExited, .mouseMoved, activity] + flags)
    }
}

public struct TrackingHoverSample: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case entered(CGPoint)
        case moved(CGPoint)
        case exited
    }

    public let phase: Phase
    public let modifiers: EventModifiers

    public init(phase: Phase, modifiers: EventModifiers = []) {
        self.phase = phase
        self.modifiers = modifiers
    }

    public var location: CGPoint? {
        switch phase {
            case .entered(let point), .moved(let point): point
            case .exited: nil
        }
    }

    public var isInside: Bool {
        switch phase {
            case .entered, .moved: true
            case .exited: false
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
public final class TrackingHoverView: NSView {
    // --- [STATE]

    public var isTrackingEnabled = true {
        didSet {
            guard isTrackingEnabled != oldValue else { return }
            if !isTrackingEnabled { emitExitIfNeeded() }
            refreshTrackingArea()
        }
    }

    public var options: TrackingHoverOptions {
        didSet {
            guard options != oldValue else { return }
            refreshTrackingArea()
        }
    }

    public var onHover: (@MainActor (TrackingHoverSample) -> Void)?
    public private(set) var isInside = false

    private var activeArea: NSTrackingArea?

    public init(
        frame: NSRect = .zero,
        options: TrackingHoverOptions = .default,
        onHover: (@MainActor (TrackingHoverSample) -> Void)? = nil,
    ) {
        self.options = options
        self.onHover = onHover
        super.init(frame: frame)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) { nil }

    isolated deinit {
        if let activeArea { removeTrackingArea(activeArea) }
    }

    // --- [GEOMETRY]

    public override var isFlipped: Bool { true }

    public override func hitTest(_: NSPoint) -> NSView? { nil }

    // --- [LIFECYCLE]

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== (unsafe window) {
            emitExitIfNeeded()
            clearTrackingArea()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refreshTrackingArea()
    }

    public override func viewDidHide() {
        super.viewDidHide()
        emitExitIfNeeded()
        clearTrackingArea()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        refreshTrackingArea()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        refreshTrackingArea()
    }

    private func clearTrackingArea() {
        guard let activeArea else { return }
        removeTrackingArea(activeArea)
        self.activeArea = nil
    }

    private func refreshTrackingArea() {
        clearTrackingArea()
        guard isTrackingEnabled, !isHiddenOrHasHiddenAncestor, let window = unsafe self.window else { return }
        if !window.acceptsMouseMovedEvents { window.acceptsMouseMovedEvents = true }
        let area = NSTrackingArea(rect: bounds, options: options.appKitOptions, owner: self, userInfo: nil)
        addTrackingArea(area)
        activeArea = area
    }

    // --- [EVENTS]

    public override func mouseEntered(with event: NSEvent) {
        guard isTrackingEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)
        let phase: TrackingHoverSample.Phase = isInside ? .moved(point) : .entered(point)
        isInside = true
        onHover?(TrackingHoverSample(phase: phase, modifiers: EventModifiers(appKitFlags: event.modifierFlags)))
    }

    public override func mouseMoved(with event: NSEvent) {
        guard isTrackingEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)
        let phase: TrackingHoverSample.Phase = isInside ? .moved(point) : .entered(point)
        isInside = true
        onHover?(TrackingHoverSample(phase: phase, modifiers: EventModifiers(appKitFlags: event.modifierFlags)))
    }

    public override func mouseExited(with event: NSEvent) {
        emitExitIfNeeded(modifiers: EventModifiers(appKitFlags: event.modifierFlags))
    }

    public func resetTracking() {
        emitExitIfNeeded()
        onHover = nil
        clearTrackingArea()
    }

    private func emitExitIfNeeded(modifiers: EventModifiers = []) {
        guard isInside else { return }
        isInside = false
        onHover?(TrackingHoverSample(phase: .exited, modifiers: modifiers))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    public func onTrackingHover(
        isEnabled: Bool = true,
        options: TrackingHoverOptions = .default,
        perform: @escaping @MainActor (TrackingHoverSample) -> Void,
    ) -> some View {
        overlay {
            TrackingHoverRepresentable(isEnabled: isEnabled, options: options, perform: perform)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct TrackingHoverRepresentable: NSViewRepresentable {
    let isEnabled: Bool
    let options: TrackingHoverOptions
    let perform: @MainActor (TrackingHoverSample) -> Void

    func makeNSView(context: Context) -> TrackingHoverView {
        let view = TrackingHoverView(options: options, onHover: perform)
        view.isTrackingEnabled = isEnabled && context.environment.isEnabled
        return view
    }

    func updateNSView(_ view: TrackingHoverView, context: Context) {
        view.options = options
        view.onHover = perform
        view.isTrackingEnabled = isEnabled && context.environment.isEnabled
    }

    static func dismantleNSView(_ view: TrackingHoverView, coordinator _: Void) {
        view.resetTracking()
    }
}
