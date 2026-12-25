public import AppKit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PressureSample: Equatable, Sendable {
    public let location: CGPoint
    public let pressure: Float
    public let stage: Int
    public let stageTransition: CGFloat
    public let behavior: NSEvent.PressureBehavior
    public let modifiers: EventModifiers

    public init(location: CGPoint, pressure: Float, stage: Int, stageTransition: CGFloat, behavior: NSEvent.PressureBehavior, modifiers: EventModifiers = []) {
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

    public static func transition(from state: Phase, isCancelled: Bool, isEnded: Bool, stage: Int?, minimumStage: Int) -> Phase? {
        let clampedMinimum = max(1, minimumStage)
        let isEndedStage = isEnded || stage.map { value in value <= 0 } == true
        return switch (state, isCancelled, isEndedStage, stage) {
        case (.possible, true, _, _), (.possible, _, true, _): .failed
        case (.began, true, _, _), (.changed, true, _, _): .cancelled
        case (.began, false, true, _), (.changed, false, true, _): .ended
        case (.possible, false, false, let value?) where value >= clampedMinimum: .began
        case (.began, false, false, .some), (.changed, false, false, .some): .changed
        case (.possible, false, false, _), (.began, false, false, nil), (.changed, false, false, nil), (.ended, _, _, _), (.cancelled, _, _, _), (.failed, _, _, _): nil
        }
    }
}

@MainActor private final class PressureRecognizer: NSGestureRecognizer {
    private(set) var sample: NSEvent?
    var minimumStage = 2
    private var observation: WindowObservation?

    isolated deinit { observation = nil }

    override func location(in view: NSView?) -> NSPoint { sample.map { event in view?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow } ?? super.location(in: view) }

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        observation = event.window.map { window in WindowObservation(for: window, onInterruption: { [weak self] _ in self?.receive(.cancelled) }) }
    }

    override func pressureChange(with event: NSEvent) {
        super.pressureChange(with: event)
        switch unsafe view?.window {
        case let window? where event.window === window: receive(event.phase, sample: event)
        default: break
        }
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        receive(.ended)
    }

    override func rightMouseUp(with event: NSEvent) {
        super.rightMouseUp(with: event)
        releaseOther()
    }

    override func otherMouseUp(with event: NSEvent) {
        super.otherMouseUp(with: event)
        releaseOther()
    }

    private func releaseOther() {
        switch observation {
        case nil: receive(.ended)
        case .some: ()
        }
    }

    override func mouseCancelled(with event: NSEvent) {
        super.mouseCancelled(with: event)
        receive(.cancelled)
    }

    override func canPrevent(_: NSGestureRecognizer) -> Bool { false }

    override func reset() {
        super.reset()
        sample = nil
        observation = nil
    }

    private func receive(_ phase: NSEvent.Phase, sample: NSEvent? = nil) {
        let next = PressureStageMachine.transition(
            from: PressureStageMachine.Phase(appKitState: state), isCancelled: phase.contains(.cancelled), isEnded: phase.contains(.ended), stage: sample?.stage, minimumStage: minimumStage)
        switch next {
        case let phase?:
            self.sample = phase == .began || phase == .changed ? sample : nil
            state = phase.appKitState
        case nil: break
        }
    }
}

private struct PressureTrackingModifier: ViewModifier {
    @MainActor private final class Tracker {
        var isActive = false

        func handle(_ sample: PressureSample?, perform: @MainActor (PressureSample?) -> Void) {
            switch (sample, isActive) {
            case (let sample?, _):
                isActive = true
                perform(sample)
            case (nil, true):
                isActive = false
                perform(nil)
            case (nil, false): break
            }
        }
    }

    let minimumStage: Int
    let configuration: NSPressureConfiguration
    let perform: @MainActor (PressureSample?) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.suppressesPointerHover) private var isSuppressed
    @Environment(\.appearsActive) private var appearsActive
    @State private var tracker = Tracker()

    func body(content: Content) -> some View {
        let acceptsPressure = isEnabled && appearsActive && !isSuppressed
        content.gesture(PressureGestureRepresentable(minimumStage: minimumStage, configuration: configuration, isEnabled: acceptsPressure) { sample in tracker.handle(sample, perform: perform) })
            .onDisappear { tracker.handle(nil, perform: perform) }
    }
}

private struct PressureGestureRepresentable: NSGestureRecognizerRepresentable {
    let minimumStage: Int
    let configuration: NSPressureConfiguration
    let isEnabled: Bool
    let perform: @MainActor (PressureSample?) -> Void

    func makeNSGestureRecognizer(context: Context) -> PressureRecognizer {
        let recognizer = PressureRecognizer(target: nil, action: nil)
        recognizer.allowedTouchTypes = []
        recognizer.isCancellableByScrollGesture = true
        recognizer.pressureConfiguration = configuration
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: PressureRecognizer, context _: Context) {
        let stage = max(1, minimumStage)
        let behavior = configuration.pressureBehavior
        switch (recognizer.minimumStage, recognizer.pressureConfiguration.pressureBehavior) {
        case (stage, behavior): break
        default:
            recognizer.isEnabled = false
            recognizer.minimumStage = stage
            recognizer.pressureConfiguration = configuration
        }
        recognizer.isEnabled = isEnabled
    }

    func handleNSGestureRecognizerAction(_ recognizer: PressureRecognizer, context: Context) {
        switch recognizer.state {
        case .began, .changed:
            switch recognizer.sample {
            case let event?:
                perform(
                    PressureSample(
                        location: context.converter.localLocation, pressure: event.pressure, stage: event.stage, stageTransition: event.stageTransition, behavior: event.pressureBehavior,
                        modifiers: EventModifiers(appKitFlags: event.modifierFlags)))
            case nil: break
            }
        case .ended, .cancelled: perform(nil)
        default: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View {
    @MainActor public func onPressureChange(
        minimumStage: Int = 2, configuration: NSPressureConfiguration = .init(pressureBehavior: .primaryDefault), perform: @escaping @MainActor (PressureSample?) -> Void
    ) -> some View { modifier(PressureTrackingModifier(minimumStage: minimumStage, configuration: configuration, perform: perform)) }
}
