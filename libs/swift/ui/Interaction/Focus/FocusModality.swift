internal import AppKit
public import Appearance
public import CasePaths
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable
public enum FocusModality: Hashable, CaseIterable, Sendable {
    case keyboard
    case pointer
}

@CasePathable
public enum FocusInputEvent: Equatable, Sendable {
    case keyDown
    case pointerDown
    case reset
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FocusModalityState: Equatable, Sendable {
    public private(set) var modality: FocusModality

    public init(initial: FocusModality = .pointer) {
        modality = initial
    }

    public mutating func receive(_ event: FocusInputEvent) -> FocusModality {
        modality =
            switch event {
                case .keyDown: .keyboard
                case .pointerDown, .reset: .pointer
            }
        return modality
    }

    public func showsFocusRing(isFocused: Bool, alwaysVisible: Bool = false) -> Bool {
        isFocused && (alwaysVisible || modality == .keyboard)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class FocusModalityTracker {
    // --- [STATE]

    public var modality: FocusModality { state.modality }
    private var state: FocusModalityState
    @ObservationIgnored private var monitor: Any?

    public init(initial: FocusModality = .pointer) {
        state = FocusModalityState(initial: initial)
    }

    isolated deinit {
        stop()
    }

    // --- [CONTROL]

    public func start() {
        guard monitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handle(event)
            return event
        }
    }

    public func stop() {
        if let monitor = monitor.take() {
            NSEvent.removeMonitor(monitor)
        }
    }

    public func record(_ event: FocusInputEvent) {
        var next = state
        guard next.receive(event) != modality else { return }
        state = next
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
            case .keyDown:
                record(.keyDown)
            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                record(.pointerDown)
            default:
                break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var focusModality: FocusModality = .pointer
}

extension View {
    public func focusModality(_ modality: FocusModality) -> some View {
        environment(\.focusModality, modality)
    }

    public func trackFocusModality(_ tracker: FocusModalityTracker? = nil) -> some View {
        modifier(FocusModalityScopeModifier(explicitTracker: tracker))
    }

    public func focusVisibleRing(
        isFocused: Bool,
        alwaysVisible: Bool = false,
        tier: SurfaceRadiusTier = .control,
    ) -> some View {
        modifier(
            FocusVisibleRingModifier(isFocused: isFocused, alwaysVisible: alwaysVisible) { theme, color, width in
                let shape = theme.radii.concentricShape(tier: tier)
                return shape.stroke(color, lineWidth: width * 2).clipShape(shape)
            }
        )
    }

    public func focusVisibleRing(
        isFocused: Bool,
        in shape: some InsettableShape,
        alwaysVisible: Bool = false,
    ) -> some View {
        modifier(
            FocusVisibleRingModifier(isFocused: isFocused, alwaysVisible: alwaysVisible) { _, color, width in
                shape.strokeBorder(color, lineWidth: width)
            }
        )
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct FocusModalityScopeModifier: ViewModifier {
    let explicitTracker: FocusModalityTracker?
    @State private var localTracker = FocusModalityTracker()

    private var activeTracker: FocusModalityTracker {
        explicitTracker ?? localTracker
    }

    func body(content: Content) -> some View {
        content
            .environment(\.focusModality, activeTracker.modality)
            .onAppear {
                activeTracker.start()
            }
            .onDisappear {
                if explicitTracker == nil {
                    localTracker.stop()
                }
            }
    }
}

private struct FocusVisibleRingModifier<Outline: View>: ViewModifier {
    let isFocused: Bool
    let alwaysVisible: Bool
    let outline: @MainActor (Theme, AdaptiveColor, CGFloat) -> Outline

    @Environment(\.focusModality) private var modality
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let isVisible = isEnabled && FocusModalityState(initial: modality).showsFocusRing(isFocused: isFocused, alwaysVisible: alwaysVisible)
        let color = appearsActive ? theme.colors.accent : theme.colors.muted
        let width: CGFloat = colorSchemeContrast == .increased ? 3 : 2
        content.overlay {
            if isVisible {
                outline(theme, color, width)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
