public import AppKit
internal import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct PressureSample: Equatable, Sendable {
    public let location: CGPoint
    public let pressure: Float
    public let stage: Int
    public let stageTransition: CGFloat
    public let behavior: NSEvent.PressureBehavior
    public let modifiers: EventModifiers

    public init(
        location: CGPoint,
        pressure: Float,
        stage: Int,
        stageTransition: CGFloat,
        behavior: NSEvent.PressureBehavior,
        modifiers: EventModifiers = [],
    ) {
        self.location = location
        self.pressure = pressure
        self.stage = stage
        self.stageTransition = stageTransition
        self.behavior = behavior
        self.modifiers = modifiers
    }
}

public struct PressureStageMachine: Equatable, Sendable {
    public enum Phase: Equatable, Hashable, Sendable {
        case possible
        case began
        case changed
        case ended
        case cancelled
        case failed

        fileprivate init(appKitState: NSGestureRecognizer.State) {
            switch appKitState {
                case .possible: self = .possible
                case .began: self = .began
                case .changed: self = .changed
                case .ended: self = .ended
                case .cancelled: self = .cancelled
                case .failed: self = .failed
                @unknown default: self = .failed
            }
        }

        fileprivate var appKitState: NSGestureRecognizer.State {
            switch self {
                case .possible: .possible
                case .began: .began
                case .changed: .changed
                case .ended: .ended
                case .cancelled: .cancelled
                case .failed: .failed
            }
        }
    }

    public static func transition(
        from state: Phase,
        isCancelled: Bool,
        isEnded: Bool,
        stage: Int?,
        minimumStage: Int,
    ) -> Phase? {
        let clampedMinimum = max(1, minimumStage)
        let terminal: Phase? =
            if isCancelled {
                .cancelled
            } else if isEnded || stage.map({ value in value <= 0 }) == true {
                .ended
            } else {
                nil
            }
        return switch (state, terminal, stage) {
            case (.possible, .some, _): .failed
            case (.began, let resolved?, _), (.changed, let resolved?, _): resolved
            case (.possible, nil, let value?) where value >= clampedMinimum: .began
            case (.began, nil, .some), (.changed, nil, .some): .changed
            default: nil
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
private final class PressureRecognizer: NSGestureRecognizer {
    private(set) var sample: NSEvent?
    var minimumStage = 2

    override func location(in view: NSView?) -> NSPoint {
        guard let sample else { return super.location(in: view) }
        let point = sample.locationInWindow
        return view?.convert(point, from: nil) ?? point
    }

    override func pressureChange(with event: NSEvent) {
        super.pressureChange(with: event)
        guard let window = unsafe view?.window, event.window === window else { return }
        receive(event.phase, sample: event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        receive(.ended)
    }

    override func mouseCancelled(with event: NSEvent) {
        super.mouseCancelled(with: event)
        receive(.cancelled)
    }

    override func canPrevent(_: NSGestureRecognizer) -> Bool { false }

    override func reset() {
        super.reset()
        sample = nil
    }

    private func receive(_ phase: NSEvent.Phase, sample: NSEvent? = nil) {
        guard
            let next = PressureStageMachine.transition(
                from: PressureStageMachine.Phase(appKitState: state),
                isCancelled: phase.contains(.cancelled),
                isEnded: phase.contains(.ended),
                stage: sample?.stage,
                minimumStage: minimumStage,
            )
        else { return }
        self.sample = next == .began || next == .changed ? sample : nil
        state = next.appKitState
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    @MainActor
    public func onPressureChange(
        minimumStage: Int = 2,
        configuration: NSPressureConfiguration = .init(pressureBehavior: .primaryDefault),
        perform: @escaping @MainActor (PressureSample?) -> Void,
    ) -> some View {
        modifier(PressureTrackingModifier(minimumStage: minimumStage, configuration: configuration, perform: perform))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct PressureTrackingModifier: ViewModifier {
    @MainActor
    private final class Tracker {
        var isActive = false

        func handle(_ sample: PressureSample?, perform: @MainActor (PressureSample?) -> Void) {
            let wasActive = isActive
            isActive = sample != nil
            if sample != nil || wasActive { perform(sample) }
        }

        func end(perform: @MainActor (PressureSample?) -> Void) {
            guard isActive else { return }
            isActive = false
            perform(nil)
        }
    }

    let minimumStage: Int
    let configuration: NSPressureConfiguration
    let perform: @MainActor (PressureSample?) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @State private var tracker = Tracker()

    func body(content: Content) -> some View {
        let acceptsPressure = isEnabled && appearsActive
        content
            .gesture(
                PressureGestureRepresentable(minimumStage: minimumStage, configuration: configuration, isEnabled: acceptsPressure) { sample in
                    tracker.handle(sample, perform: perform)
                }
            )
            .onChange(of: acceptsPressure) { _, accepts in
                if !accepts { tracker.end(perform: perform) }
            }
            .onDisappear {
                tracker.end(perform: perform)
            }
    }
}

private struct PressureGestureRepresentable: NSGestureRecognizerRepresentable {
    let minimumStage: Int
    let configuration: NSPressureConfiguration
    let isEnabled: Bool
    let perform: @MainActor (PressureSample?) -> Void

    func makeNSGestureRecognizer(context: Context) -> PressureRecognizer {
        let recognizer = PressureRecognizer(target: nil, action: nil)
        recognizer.isCancellableByScrollGesture = true
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: PressureRecognizer, context _: Context) {
        recognizer.minimumStage = max(1, minimumStage)
        recognizer.pressureConfiguration = configuration
        recognizer.isEnabled = isEnabled
    }

    func handleNSGestureRecognizerAction(_ recognizer: PressureRecognizer, context: Context) {
        switch recognizer.state {
            case .began, .changed:
                guard let sample = recognizer.sample else { return }
                perform(
                    PressureSample(
                        location: context.converter.localLocation,
                        pressure: sample.pressure,
                        stage: sample.stage,
                        stageTransition: sample.stageTransition,
                        behavior: sample.pressureBehavior,
                        modifiers: EventModifiers(appKitFlags: sample.modifierFlags),
                    )
                )
            case .ended, .cancelled:
                perform(nil)
            default:
                break
        }
    }
}
