public import AppKit
public import CoreGraphics
internal import Desktop
internal import Foundation
public import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum PointerEventSource: Sendable {
    case appKit
    case owner
}

public struct PointerSample: Equatable, Sendable {
    public static let idle = Self()

    public let location: CGPoint
    public let velocity: CGVector
    public let modifiers: EventModifiers
    public let pressedButtons: MouseButton.Mask
    public let isInside: Bool
    public let pen: Contact.Pen?

    public init(location: CGPoint = .zero, velocity: CGVector = .zero, modifiers: EventModifiers = [], pressedButtons: MouseButton.Mask = [], isInside: Bool = false, pen: Contact.Pen? = nil) {
        self.location = location.finiteOrZero
        self.velocity = velocity.finiteOrZero
        self.modifiers = modifiers
        self.pressedButtons = pressedButtons
        self.isInside = isInside
        self.pen = pen
    }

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

@MainActor private final class PointerSampler {
    var bounds = CGRect.zero
    private var isPressed = false
    private var velocity = VelocityEstimator()
    private var latest: PointerSample?
    private weak var channel: SurfaceInteractionChannel?
    private let source = UUID()

    isolated deinit { channel?.update(nil, from: source) }

    private static var pressedButtons: MouseButton.Mask { MouseButton.Mask(rawValue: NSEvent.pressedMouseButtons) }

    func hover(over location: CGPoint?, on channel: SurfaceInteractionChannel?) -> PointerSample? {
        switch (isPressed, location) {
        case (true, _): nil
        case (false, let location?): sample(at: location, timestamp: ProcessInfo.processInfo.systemUptime, buttons: Self.pressedButtons, pen: Tablet.shared.hovering, on: channel)
        case (false, nil): leave()
        }
    }

    func press(_ contact: Contact, isInside: Bool, on channel: SurfaceInteractionChannel?) -> PointerSample? {
        isPressed = true
        return sample(at: contact.location, timestamp: contact.timestamp, isInside: isInside, buttons: Self.pressedButtons.union(MouseButton.Mask(contact.button)), pen: contact.pen, on: channel)
    }

    func release(_ contact: Contact?, isInside: Bool, on channel: SurfaceInteractionChannel?) -> PointerSample? {
        isPressed = false
        return switch (contact, isInside) {
        case (let contact?, true): sample(at: contact.location, timestamp: contact.timestamp, buttons: Self.pressedButtons.subtracting(MouseButton.Mask(contact.button)), pen: contact.pen, on: channel)
        case (.some, false), (nil, _): leave()
        }
    }

    func show(on next: SurfaceInteractionChannel?) {
        switch channel {
        case let stale? where stale !== next: stale.update(nil, from: source)
        case .some, nil: ()
        }
        channel = next
        switch latest {
        case let latest?: next?.update(latest.surfaceInteraction(in: bounds.size, at: bounds.origin), from: source)
        case nil: ()
        }
    }

    private func sample(at location: CGPoint, timestamp: TimeInterval, isInside: Bool = true, buttons: MouseButton.Mask, pen: Contact.Pen?, on channel: SurfaceInteractionChannel?) -> PointerSample? {
        velocity = velocity.recording(location, at: timestamp)
        let next = PointerSample(location: location, velocity: velocity.velocity, modifiers: EventModifiers(appKitFlags: NSEvent.modifierFlags), pressedButtons: buttons, isInside: isInside, pen: pen)
        let isRepeated = next == latest
        latest = next
        show(on: channel)
        return isRepeated ? nil : next
    }

    private func leave() -> PointerSample? {
        velocity = VelocityEstimator()
        return latest.take().map { last in
            channel?.update(nil, from: source)
            channel = nil
            return PointerSample(location: last.location, modifiers: last.modifiers)
        }
    }
}

struct PointerSampling<Outline: Shape, Space: CoordinateSpaceProtocol>: ViewModifier {
    let outline: Outline
    let space: Space
    let channel: SurfaceInteractionChannel?
    let isEnabled: Bool
    var followsPress = true
    var perform: @MainActor (PointerSample) -> Void = { _ in }

    @State private var sampler = PointerSampler()

    func body(content: Content) -> some View {
        content.modifier(
            HoverTracking(outline: outline, space: space, isEnabled: isEnabled) { place in
                switch place {
                case .inside(let location): report(sampler.hover(over: location, on: channel))
                case .outside, .refused: report(sampler.hover(over: nil, on: channel))
                }
            }
        ).modifier(
            ContactModifier(
                rule: Contact.Rule(isCancelledByEscape: false), space: space, isEnabled: isEnabled && followsPress, shouldBegin: { contact in !contact.modifiers.contains(.control) },
                changed: { contact in report(sampler.press(contact, isInside: contains(contact.location), on: channel)) },
                ended: { contact in report(sampler.release(contact, isInside: contact.map { contains($0.location) } ?? false, on: channel)) })
        ).background {
            GeometryReader { proxy in
                Color.clear.onChange(of: proxy.frame(in: space), initial: true) { _, frame in
                    sampler.bounds = frame
                    sampler.show(on: channel)
                }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }.onChange(of: channel.map(ObjectIdentifier.init)) { sampler.show(on: channel) }
    }

    private func contains(_ location: CGPoint) -> Bool { sampler.bounds.contains(location) && (Outline.self == Rectangle.self || outline.path(in: sampler.bounds).contains(location)) }

    private func report(_ sample: PointerSample?) {
        switch sample {
        case let sample?: perform(sample)
        case nil: ()
        }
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
    public func onPointerSample(
        in shape: some Shape = Rectangle(), coordinateSpace: some CoordinateSpaceProtocol = .local, channel: SurfaceInteractionChannel? = nil, isEnabled: Bool = true,
        perform: @escaping @MainActor (PointerSample) -> Void = { _ in }
    ) -> some View { modifier(PointerSampling(outline: shape, space: coordinateSpace, channel: channel, isEnabled: isEnabled, perform: perform)) }
}
