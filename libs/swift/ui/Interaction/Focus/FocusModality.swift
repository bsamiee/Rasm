internal import AppKit
public import CasePaths
import Observation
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

    public private(set) var modality: FocusModality
    @ObservationIgnored private var state: FocusModalityState
    @ObservationIgnored private var monitor: Any?

    public init(initial: FocusModality = .pointer) {
        state = FocusModalityState(initial: initial)
        modality = initial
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
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        monitor = nil
    }

    public func record(_ event: FocusInputEvent) {
        let updated = state.receive(event)
        if modality != updated {
            modality = updated
        }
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
        in shape: some InsettableShape = RoundedRectangle(cornerRadius: 6),
    ) -> some View {
        modifier(FocusVisibleRingModifier(isFocused: isFocused, alwaysVisible: alwaysVisible, shape: shape))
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

private struct FocusVisibleRingModifier<Outline: InsettableShape>: ViewModifier {
    let isFocused: Bool
    let alwaysVisible: Bool
    let shape: Outline

    @Environment(\.focusModality) private var modality
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.pixelLength) private var pixelLength

    func body(content: Content) -> some View {
        let isVisible = isEnabled && FocusModalityState(initial: modality).showsFocusRing(isFocused: isFocused, alwaysVisible: alwaysVisible)
        content.overlay {
            if isVisible {
                shape.strokeBorder(.tint, lineWidth: max(2, 2 * pixelLength))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
