public import AppKit
public import CoreGraphics
public import Foundation
public import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct MouseButton: RawRepresentable, Hashable, Sendable {
    // --- [MASK]

    public struct Mask: OptionSet, Hashable, Sendable {
        public static let left = Self(MouseButton.left)
        public static let right = Self(MouseButton.right)
        public static let center = Self(MouseButton.center)
        public static let back = Self(MouseButton.back)
        public static let forward = Self(MouseButton.forward)

        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        public init(_ button: MouseButton) {
            self.init(rawValue: button.mask)
        }

        public init(appKitPressedButtons: Int) {
            self.init(rawValue: appKitPressedButtons)
        }

        public func contains(_ button: MouseButton) -> Bool {
            contains(Self(button))
        }
    }

    // --- [PRESETS]

    public static let left = Self(unchecked: Int(CGMouseButton.left.rawValue))
    public static let right = Self(unchecked: Int(CGMouseButton.right.rawValue))
    public static let center = Self(unchecked: Int(CGMouseButton.center.rawValue))
    public static let back = Self(unchecked: 3)
    public static let forward = Self(unchecked: 4)

    // --- [STORAGE]

    public let rawValue: Int

    public init?(rawValue: Int) {
        guard (0..<Int.bitWidth).contains(rawValue) else { return nil }
        self.rawValue = rawValue
    }

    public init(_ button: CGMouseButton) {
        self.init(unchecked: min(max(0, Int(button.rawValue)), Int.bitWidth - 1))
    }

    private init(unchecked index: Int) {
        self.rawValue = index
    }

    public var mask: Int { 1 << rawValue }

    public var isAuxiliary: Bool { rawValue >= Self.center.rawValue }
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

private struct VelocitySample: Equatable, Sendable {
    let location: CGPoint
    let timestamp: TimeInterval
}

public struct PointerVelocityFilter: Equatable, Sendable {
    // --- [STATE]

    public let maximumSampleGap: TimeInterval
    public let smoothing: Double
    private var lastSample: VelocitySample?
    public private(set) var velocity: CGVector = .zero

    public init(maximumSampleGap: TimeInterval = 0.2, smoothing: Double = 0.35) {
        self.maximumSampleGap = maximumSampleGap.isFinite && maximumSampleGap > 0 ? maximumSampleGap : 0.2
        self.smoothing = smoothing.isFinite ? min(max(smoothing, 0), 1) : 0.35
    }

    // --- [TRANSITIONS]

    public mutating func sample(location: CGPoint, timestamp: TimeInterval) -> CGVector {
        guard location.isFinite, timestamp.isFinite else {
            reset()
            return .zero
        }
        defer { lastSample = VelocitySample(location: location, timestamp: timestamp) }
        guard let previous = lastSample else {
            velocity = .zero
            return .zero
        }
        let dt = timestamp - previous.timestamp
        guard dt > 0, dt <= maximumSampleGap else {
            velocity = .zero
            return .zero
        }
        let instantaneous = CGVector(dx: (location.x - previous.location.x) / dt, dy: (location.y - previous.location.y) / dt)
        let alpha = CGFloat(smoothing)
        velocity = CGVector(
            dx: velocity.dx + (instantaneous.dx - velocity.dx) * alpha,
            dy: velocity.dy + (instantaneous.dy - velocity.dy) * alpha,
        )
        return velocity
    }

    public mutating func reset() {
        lastSample = nil
        velocity = .zero
    }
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

    public init(
        location: CGPoint = .zero,
        velocity: CGVector = .zero,
        modifiers: EventModifiers = [],
        pressedButtons: MouseButton.Mask = [],
        isInside: Bool = false,
    ) {
        self.location = location.finiteOrZero
        self.velocity = velocity.finiteOrZero
        self.modifiers = modifiers
        self.pressedButtons = pressedButtons
        self.isInside = isInside
    }

    // --- [PROJECTIONS]

    public func surfaceInteraction(
        in size: CGSize,
        phase: SurfaceInteraction.Phase? = nil,
    ) -> SurfaceInteraction {
        let defaultPhase: SurfaceInteraction.Phase =
            switch (isInside, pressedButtons.isEmpty) {
                case (false, true): .idle
                case (_, false): .pressed
                case (true, true): .hovered
            }
        return SurfaceInteraction(
            phase: phase ?? defaultPhase,
            normalizedLocation: location.normalized(in: size),
            velocity: velocity,
        )
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGPoint {
    var isFinite: Bool { x.isFinite && y.isFinite }

    var finiteOrZero: Self {
        Self(x: x.isFinite ? x : 0, y: y.isFinite ? y : 0)
    }

    func normalized(in size: CGSize) -> Self {
        guard size.isPositiveFinite, isFinite else { return Self(x: 0.5, y: 0.5) }
        return Self(x: x / size.width, y: y / size.height)
    }
}

extension CGSize {
    var isPositiveFinite: Bool {
        width.isFinite && height.isFinite && width > 0 && height > 0
    }

    var finiteOrZero: Self {
        width.isFinite && height.isFinite ? self : .zero
    }
}

extension CGVector {
    var finiteOrZero: Self {
        Self(dx: dx.isFinite ? dx : 0, dy: dy.isFinite ? dy : 0)
    }
}

extension EventModifiers {
    private static let appKitMapping: [(flag: NSEvent.ModifierFlags, modifier: EventModifiers)] = [
        (.capsLock, .capsLock),
        (.shift, .shift),
        (.control, .control),
        (.option, .option),
        (.command, .command),
        (.numericPad, .numericPad),
    ]

    public init(appKitFlags flags: NSEvent.ModifierFlags) {
        self = Self(Self.appKitMapping.compactMap { entry in flags.contains(entry.flag) ? entry.modifier : nil })
    }
}

extension View {
    @MainActor
    public func onAuxiliaryClick(
        _ button: MouseButton = .center,
        count: Int = 1,
        perform: @escaping @MainActor () -> Void,
    ) -> some View {
        gesture(
            AuxiliaryButtonRecognizer(
                button: button,
                make: { NSClickGestureRecognizer(target: nil, action: nil) },
                buttonMask: \.buttonMask,
                setting: \.numberOfClicksRequired,
                value: count > 0 ? count : nil,
                perform: { state in
                    if state == .ended { perform() }
                },
            )
        )
    }

    @MainActor
    public func onAuxiliaryHold(
        _ button: MouseButton = .center,
        minimumDuration: TimeInterval? = nil,
        perform: @escaping @MainActor (HoldPhase) -> Void,
    ) -> some View {
        modifier(AuxiliaryButtonHold(button: button, minimumDuration: minimumDuration, perform: perform))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct AuxiliaryButtonHold: ViewModifier {
    @MainActor
    private final class Tracker {
        var isActive = false

        func receive(_ phase: HoldPhase, perform: @MainActor (HoldPhase) -> Void) {
            switch (phase, isActive) {
                case (.began, false):
                    isActive = true
                    perform(.began)
                case (.ended, true), (.cancelled, true):
                    isActive = false
                    perform(phase)
                default:
                    break
            }
        }
    }

    let button: MouseButton
    let minimumDuration: TimeInterval?
    let perform: @MainActor (HoldPhase) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var tracker = Tracker()

    func body(content: Content) -> some View {
        let duration = minimumDuration ?? NSEvent.doubleClickInterval
        content
            .gesture(
                AuxiliaryButtonRecognizer(
                    button: button,
                    make: { NSPressGestureRecognizer(target: nil, action: nil) },
                    buttonMask: \.buttonMask,
                    setting: \.minimumPressDuration,
                    value: duration.isFinite && duration >= 0 ? duration : nil,
                    perform: { state in
                        if let phase = HoldPhase(recognizerState: state) {
                            tracker.receive(phase, perform: perform)
                        }
                    },
                )
            )
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { tracker.receive(.cancelled, perform: perform) }
            }
            .onDisappear {
                tracker.receive(.cancelled, perform: perform)
            }
    }
}

private struct AuxiliaryButtonRecognizer<Recognizer: NSGestureRecognizer, Value: Equatable>: NSGestureRecognizerRepresentable {
    let button: MouseButton
    let make: @MainActor () -> Recognizer
    let buttonMask: ReferenceWritableKeyPath<Recognizer, Int>
    let setting: ReferenceWritableKeyPath<Recognizer, Value>
    let value: Value?
    let perform: @MainActor (NSGestureRecognizer.State) -> Void

    @Environment(\.isEnabled) private var isEnabled

    func makeNSGestureRecognizer(context: Context) -> Recognizer {
        let recognizer = make()
        recognizer.allowedTouchTypes = []
        recognizer.isCancellableByScrollGesture = true
        recognizer.delaysOtherMouseButtonEvents = false
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: Recognizer, context _: Context) {
        guard isEnabled, button.isAuxiliary, let value else {
            recognizer.isEnabled = false
            return
        }
        let mask = button.mask
        if recognizer[keyPath: buttonMask] != mask || recognizer[keyPath: setting] != value {
            recognizer.isEnabled = false
            recognizer[keyPath: buttonMask] = mask
            recognizer[keyPath: setting] = value
        }
        recognizer.isEnabled = true
    }

    func handleNSGestureRecognizerAction(_ recognizer: Recognizer, context _: Context) {
        perform(recognizer.state)
    }
}
