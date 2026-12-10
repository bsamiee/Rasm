internal import AppKit
public import CoreGraphics
public import Foundation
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

    private init(unchecked rawValue: Int) {
        self.rawValue = rawValue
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

// --- [OPERATIONS] ----------------------------------------------------------------------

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
