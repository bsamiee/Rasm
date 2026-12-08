public import AppKit
public import CoreGraphics
public import Foundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct PointerRest: Sendable {
    private let movement: CGFloat
    private var origin: CGPoint?

    public init(movement: CGFloat = 2) {
        self.movement = movement.isFinite ? max(0, movement) : 2
    }

    public mutating func suppress(at point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite else { return }
        origin = point
    }

    public mutating func accepts(_ point: CGPoint) -> Bool {
        guard point.x.isFinite, point.y.isFinite else { return false }
        guard let origin else { return true }
        guard hypot(point.x - origin.x, point.y - origin.y) > movement else { return false }
        self.origin = nil
        return true
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var suppressesPointerHover = false
}

extension View {
    public func onAdmittedHover(_ action: @escaping @MainActor (Bool) -> Void) -> some View {
        modifier(AdmittedHover(action: action))
    }

    @MainActor
    public func onAuxiliaryClick(
        _ buttonNumber: Int = Int(CGMouseButton.center.rawValue),
        count: Int = 1,
        perform: @escaping @MainActor () -> Void,
    ) -> some View {
        gesture(
            AuxiliaryButtonRecognizer(
                buttonNumber: buttonNumber,
                make: { NSClickGestureRecognizer(target: nil, action: nil) },
                buttonMask: \.buttonMask,
                setting: \.numberOfClicksRequired,
                value: count > 0 ? count : nil,
                perform: { state in if state == .ended { perform() } },
            )
        )
    }

    @MainActor
    public func onAuxiliaryHold(
        _ buttonNumber: Int = Int(CGMouseButton.center.rawValue),
        minimumDuration: TimeInterval? = nil,
        perform: @escaping @MainActor (NSGestureRecognizer.State) -> Void,
    ) -> some View {
        modifier(AuxiliaryButtonHold(buttonNumber: buttonNumber, minimumDuration: minimumDuration, perform: perform))
    }
}

private struct AdmittedHover: ViewModifier {
    let action: @MainActor (Bool) -> Void

    @Environment(\.suppressesPointerHover) private var suppressed
    @Environment(\.isEnabled) private var enabled
    @State private var inside = false
    @State private var reported = false

    func body(content: Content) -> some View {
        content
            .onHover { inside = $0 }
            .onChange(of: inside && enabled && !suppressed) { _, admitted in
                guard admitted != reported else { return }
                reported = admitted
                action(admitted)
            }
            .onDisappear {
                inside = false
                if reported {
                    reported = false
                    action(false)
                }
            }
    }
}

private struct AuxiliaryButtonHold: ViewModifier {
    let buttonNumber: Int
    let minimumDuration: TimeInterval?
    let perform: @MainActor (NSGestureRecognizer.State) -> Void

    @State private var active: (@MainActor (NSGestureRecognizer.State) -> Void)?

    func body(content: Content) -> some View {
        let duration = minimumDuration ?? NSEvent.doubleClickInterval
        return
            content
            .gesture(
                AuxiliaryButtonRecognizer(
                    buttonNumber: buttonNumber,
                    make: { NSPressGestureRecognizer(target: nil, action: nil) },
                    buttonMask: \.buttonMask,
                    setting: \.minimumPressDuration,
                    value: duration.isFinite && duration >= 0 ? duration : nil,
                    perform: receive,
                )
            )
            .onDisappear { receive(.cancelled) }
    }

    private func receive(_ state: NSGestureRecognizer.State) {
        switch state {
            case .began where active == nil:
                active = perform
                perform(.began)
            case .ended, .cancelled:
                let callback = active
                active = nil
                callback?(state)
            default:
                break
        }
    }
}

private struct AuxiliaryButtonRecognizer<Recognizer: NSGestureRecognizer, Value: Equatable>: NSGestureRecognizerRepresentable {
    let buttonNumber: Int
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
        updateNSGestureRecognizer(recognizer, context: context)
        return recognizer
    }

    func updateNSGestureRecognizer(_ recognizer: Recognizer, context _: Context) {
        let auxiliaryButtons = Int(CGMouseButton.center.rawValue)..<Int.bitWidth
        guard isEnabled, auxiliaryButtons.contains(buttonNumber), let value else {
            recognizer.isEnabled = false
            return
        }
        let mask = 1 << buttonNumber
        if recognizer[keyPath: buttonMask] != mask || recognizer[keyPath: setting] != value {
            recognizer.isEnabled = false
            recognizer[keyPath: buttonMask] = mask
            recognizer.delaysOtherMouseButtonEvents = false
            recognizer[keyPath: setting] = value
        }
        recognizer.isEnabled = true
    }

    func handleNSGestureRecognizerAction(_ recognizer: Recognizer, context _: Context) {
        perform(recognizer.state)
    }
}
