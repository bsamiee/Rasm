public import AppKit
public import CoreGraphics
internal import Desktop
public import Foundation
public import Pointer
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum PointerEventSource: Sendable {
    case appKit
    case owner
}

public enum HoldPhase: Equatable, Hashable, Sendable {
    case began
    case ended
    case cancelled

    fileprivate init?(recognizerState: NSGestureRecognizer.State) {
        switch recognizerState {
        case .began: self = .began
        case .ended: self = .ended
        case .cancelled, .failed: self = .cancelled
        default: return nil
        }
    }
}

public struct PointerVelocityFilter: Equatable, Sendable {
    // --- [STATE]

    private struct Sample: Equatable, Sendable {
        let location: CGPoint
        let timestamp: TimeInterval
        let velocity: CGVector
    }

    public let maximumSampleGap: TimeInterval
    public let smoothing: Double
    private var latest: Sample?

    public var velocity: CGVector { latest?.velocity ?? .zero }

    public init(maximumSampleGap: TimeInterval = 0.2, smoothing: Double = 0.35) {
        self.maximumSampleGap = maximumSampleGap.isFinite && maximumSampleGap > 0 ? maximumSampleGap : 0.2
        self.smoothing = smoothing.isFinite ? min(max(smoothing, 0), 1) : 0.35
    }

    private init(maximumSampleGap: TimeInterval, smoothing: Double, latest: Sample?) {
        self.maximumSampleGap = maximumSampleGap
        self.smoothing = smoothing
        self.latest = latest
    }

    // --- [TRANSITIONS]

    func advancing(to location: CGPoint, timestamp: TimeInterval) -> Self {
        let next: Sample? =
            switch (location.isFinite, timestamp.isFinite) {
            case (true, true): Sample(location: location, timestamp: timestamp, velocity: estimate(at: location, timestamp: timestamp))
            default: nil
            }
        return Self(maximumSampleGap: maximumSampleGap, smoothing: smoothing, latest: next)
    }

    private func estimate(at location: CGPoint, timestamp: TimeInterval) -> CGVector {
        latest.map { previous in
            let elapsed = timestamp - previous.timestamp
            switch elapsed {
            case let elapsed where elapsed > 0 && elapsed <= maximumSampleGap:
                let weight = CGFloat(smoothing)
                let dx = (location.x - previous.location.x) / elapsed
                let dy = (location.y - previous.location.y) / elapsed
                return CGVector(dx: (1 - weight) * previous.velocity.dx + weight * dx, dy: (1 - weight) * previous.velocity.dy + weight * dy).finiteOrZero
            default: return .zero
            }
        } ?? .zero
    }

    public mutating func sample(location: CGPoint, timestamp: TimeInterval) -> CGVector {
        self = advancing(to: location, timestamp: timestamp)
        return velocity
    }

    public mutating func reset() { latest = nil }
}

public struct PointerSample: Equatable, Sendable {
    // --- [PRESETS]

    public static let idle = Self()

    // --- [FIELDS]

    public let location: CGPoint
    public let velocity: CGVector
    public let modifiers: EventModifiers
    public let pressedButtons: MouseButton.Mask
    public let isInside: Bool

    public init(location: CGPoint = .zero, velocity: CGVector = .zero, modifiers: EventModifiers = [], pressedButtons: MouseButton.Mask = [], isInside: Bool = false) {
        self.location = location.finiteOrZero
        self.velocity = velocity.finiteOrZero
        self.modifiers = modifiers
        self.pressedButtons = pressedButtons
        self.isInside = isInside
    }

    // --- [PROJECTIONS]

    public func surfaceInteraction(in size: CGSize, at origin: CGPoint = .zero, phase: SurfaceInteraction.Phase? = nil) -> SurfaceInteraction {
        let defaultPhase: SurfaceInteraction.Phase =
            switch (isInside, pressedButtons.isEmpty) {
            case (false, true): .idle
            case (_, false): .pressed
            case (true, true): .hovered
            }
        let local = CGPoint(x: location.x - origin.x, y: location.y - origin.y)
        return SurfaceInteraction(phase: phase ?? defaultPhase, normalizedLocation: local.normalized(in: size), velocity: velocity)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGPoint {
    var finiteOrZero: Self { Self(x: x.isFinite ? x : 0, y: y.isFinite ? y : 0) }

    func normalized(in size: CGSize) -> Self { size.isPositiveFinite && isFinite ? Self(x: x / size.width, y: y / size.height) : Self(x: 0.5, y: 0.5) }
}

extension CGSize { var finiteOrZero: Self { isFinite ? self : .zero } }

extension EventModifiers {
    private static let appKitMapping: [(flag: NSEvent.ModifierFlags, modifier: EventModifiers)] = [
        (.capsLock, .capsLock), (.shift, .shift), (.control, .control), (.option, .option), (.command, .command), (.numericPad, .numericPad)
    ]

    public init(appKitFlags flags: NSEvent.ModifierFlags) { self = Self(Self.appKitMapping.compactMap { entry in flags.contains(entry.flag) ? entry.modifier : nil }) }
}

extension View {
    @MainActor public func onAuxiliaryClick(_ button: MouseButton = .center, count: Int = 1, perform: @escaping @MainActor () -> Void) -> some View {
        gesture(
            AuxiliaryButtonRecognizer(
                button: button, make: { NSClickGestureRecognizer(target: nil, action: nil) }, buttonMask: \.buttonMask, setting: \.numberOfClicksRequired, value: count, acceptsSetting: count > 0,
                perform: { state in
                    switch state {
                    case .ended: perform()
                    default: break
                    }
                }))
    }

    @MainActor public func onAuxiliaryHold(_ button: MouseButton = .center, minimumDuration: TimeInterval? = nil, perform: @escaping @MainActor (HoldPhase) -> Void) -> some View {
        modifier(AuxiliaryButtonHold(button: button, minimumDuration: minimumDuration, perform: perform))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct AuxiliaryButtonHold: ViewModifier {
    @MainActor private final class Tracker {
        var isActive = false

        func receive(_ phase: HoldPhase, perform: @MainActor (HoldPhase) -> Void) {
            switch (phase, isActive) {
            case (.began, false):
                isActive = true
                perform(.began)
            case (.ended, true), (.cancelled, true):
                isActive = false
                perform(phase)
            default: break
            }
        }
    }

    let button: MouseButton
    let minimumDuration: TimeInterval?
    let perform: @MainActor (HoldPhase) -> Void

    @State private var tracker = Tracker()

    func body(content: Content) -> some View {
        content.gesture(
            AuxiliaryButtonRecognizer(
                button: button, make: { NSPressGestureRecognizer(target: nil, action: nil) }, buttonMask: \.buttonMask, setting: \.minimumPressDuration, value: minimumDuration,
                acceptsSetting: minimumDuration.map { $0.isFinite && $0 >= 0 } ?? true,
                perform: { state in
                    switch HoldPhase(recognizerState: state) {
                    case let phase?: tracker.receive(phase, perform: perform)
                    case nil: break
                    }
                })
        ).onDisappear { tracker.receive(.cancelled, perform: perform) }
    }
}

private struct AuxiliaryButtonRecognizer<Recognizer: NSGestureRecognizer, Value: Equatable>: NSGestureRecognizerRepresentable {
    @MainActor final class Coordinator { var nativeValue: Value? }

    let button: MouseButton
    let make: @MainActor () -> Recognizer
    let buttonMask: ReferenceWritableKeyPath<Recognizer, Int>
    let setting: ReferenceWritableKeyPath<Recognizer, Value>
    let value: Value?
    let acceptsSetting: Bool
    let perform: @MainActor (NSGestureRecognizer.State) -> Void

    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator(converter _: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeNSGestureRecognizer(context: Context) -> Recognizer {
        let recognizer = make()
        context.coordinator.nativeValue = recognizer[keyPath: setting]
        recognizer.allowedTouchTypes = []
        recognizer.isCancellableByScrollGesture = true
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: Recognizer, context: Context) {
        switch (isEnabled && button.isAuxiliary && acceptsSetting, value ?? context.coordinator.nativeValue) {
        case (true, let value?):
            let mask = button.mask
            switch (recognizer[keyPath: buttonMask], recognizer[keyPath: setting]) {
            case (mask, value): break
            default:
                recognizer.isEnabled = false
                recognizer[keyPath: buttonMask] = mask
                recognizer[keyPath: setting] = value
            }
            recognizer.delaysOtherMouseButtonEvents = false
            recognizer.isEnabled = true
        default: recognizer.isEnabled = false
        }
    }

    func handleNSGestureRecognizerAction(_ recognizer: Recognizer, context _: Context) { perform(recognizer.state) }
}
