public import AppKit
public import CoreGraphics
internal import Desktop
internal import Foundation
public import Keyboard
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
        let defaultPhase: SurfaceInteraction.Phase = pressedButtons.isEmpty ? (isInside ? .hovered : .idle) : .pressed
        let local = CGPoint(x: location.x - origin.x, y: location.y - origin.y)
        return SurfaceInteraction(phase: phase ?? defaultPhase, normalizedLocation: local.normalized(in: size), velocity: velocity)
    }
}

@MainActor private final class PointerSampler {
    struct Placement: Equatable {
        let frame: CGRect
        let size: CGSize
    }

    var place = Placement(frame: .zero, size: .zero)
    var tablet: Tablet?
    private var proximity: Tablet.ExitObservation?
    private var isPressed = false
    private var velocity = VelocityEstimator<CGPoint.AnimatableData>()
    private var latest: PointerSample?
    private let surface = SurfaceInteractionSource()

    func hover(over place: HoverPlace) -> PointerSample? {
        switch (isPressed, place) {
        case (true, _): return nil
        case (false, .inside(let location)):
            let event = NSApp.currentEvent
            velocity = velocity.recording(location, at: .seconds(ProcessInfo.processInfo.systemUptime))
            let pressed = MouseButton.Mask(rawValue: NSEvent.pressedMouseButtons)
            let modifiers = EventModifiers(appKitFlags: NSEvent.modifierFlags)
            return PointerSample(location: location, velocity: velocity.velocity, modifiers: modifiers, pressedButtons: pressed, isInside: true, pen: event.flatMap { Contact.Pen($0, on: tablet) })
        case (false, .outside), (false, .refused): return departure
        }
    }

    func follow(_ contact: Contact?, isPressed: Bool, isInside: Bool) -> PointerSample? {
        let held = latest?.pressedButtons ?? []
        (self.isPressed, velocity) = (isPressed, VelocityEstimator<CGPoint.AnimatableData>())
        switch (contact, isPressed, isInside) {
        case (let contact?, true, _), (let contact?, false, true):
            let button = MouseButton.Mask(contact.button)
            let buttons = isPressed ? held.union(button) : held.subtracting(button)
            return PointerSample(location: contact.location, velocity: contact.velocity, modifiers: contact.modifiers, pressedButtons: buttons, isInside: isInside, pen: contact.pen)
        case (nil, true, _): return nil
        case (nil, false, _), (.some, false, false): return departure
        }
    }

    func show(on channel: SurfaceInteractionChannel?) { surface.show(latest?.surfaceInteraction(in: place.frame.size, at: place.frame.origin), on: channel) }

    func publish(_ sample: PointerSample?, on channel: SurfaceInteractionChannel?, perform: @escaping @MainActor (PointerSample) -> Void) {
        switch sample {
        case nil: return
        case let next?:
            let previous = exchange(&latest, with: next.isInside || isPressed ? next : nil)
            velocity = latest == nil ? VelocityEstimator<CGPoint.AnimatableData>() : velocity
            let device = isPressed ? nil : latest?.pen?.device
            proximity = device.flatMap { device in
                let current = previous?.pen?.device == device ? proximity : nil
                return current ?? tablet?.onExit(of: device) { [weak self] in self?.publish(self?.departure, on: nil, perform: perform) }
            }
            show(on: latest == nil ? nil : channel)
            switch previous {
            case next: return
            case .some, nil: perform(next)
            }
        }
    }

    private var departure: PointerSample? { latest.map { PointerSample(location: $0.location, modifiers: $0.modifiers) } }
}

struct PointerSampling<Outline: Shape, Space: CoordinateSpaceProtocol>: ViewModifier {
    let outline: Outline
    let space: Space
    let channel: SurfaceInteractionChannel?
    let isEnabled: Bool
    let press: Contact.Rule?
    var excluding: EventModifiers = .control
    var dwell = HoverDwell.immediate
    var onHover: (@MainActor (Bool) -> Void)? = nil
    var perform: @MainActor (PointerSample) -> Void = { _ in }

    @Environment(\.layoutDirection) private var direction
    @Environment(\.isEnabled) private var enabled

    @State private var sampler = PointerSampler()

    func body(content: Content) -> some View {
        let tracks = enabled && isEnabled
        let hover: @MainActor (Bool, Bool) -> Void = { _, inside in onHover?(inside) }
        let sample: @MainActor (HoverPlace) -> Void = { place in publish(sampler.hover(over: place)) }
        content.modifier(
            HoverIntent(outline: outline, space: space, target: true, dwell: { dwell }, isEnabled: isEnabled || onHover != nil, sample: isEnabled ? sample : nil, action: onHover == nil ? nil : hover)
        ).modifier(
            ContactModifier(
                rule: press ?? .init(), space: space, isEnabled: isEnabled && press != nil, shouldBegin: { contact in contact.modifiers.isDisjoint(with: excluding) && contains(contact) },
                changed: { contact in publish(sampler.follow(contact, isPressed: true, isInside: contains(contact))) },
                ended: { contact in publish(sampler.follow(contact, isPressed: false, isInside: contact.map(contains) == true)) })
        ).background {
            tracks
                ? GeometryReader { proxy in
                    Color.clear.onChange(of: PointerSampler.Placement(frame: proxy.frame(in: space), size: proxy.size), initial: true) { _, place in
                        sampler.place = place
                        sampler.show(on: channel)
                    }
                }.allowsHitTesting(false).accessibilityHidden(true).onAppear { sampler.tablet = .observing() }.onDisappear(perform: leave) : nil
        }.onChange(of: channel.map(ObjectIdentifier.init)) { sampler.show(on: channel) }
    }

    private func leave() {
        sampler.tablet = nil
        publish(sampler.follow(nil, isPressed: false, isInside: false))
    }

    private func publish(_ sample: PointerSample?) { sampler.publish(sample, on: channel, perform: perform) }

    private func contains(_ contact: Contact) -> Bool {
        let local = CGRect(origin: .zero, size: sampler.place.size)
        let point = contact.localLocation.applying(outline.layoutDirectionBehavior.transform(in: local, for: direction))
        return local.contains(contact.localLocation) && (Outline.self == Rectangle.self || outline.path(in: local).contains(point))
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

    public init(appKitFlags flags: NSEvent.ModifierFlags) { self = Self(Self.appKitMapping.lazy.compactMap { entry in flags.contains(entry.flag) ? entry.modifier : nil }) }

    public init(_ modifiers: Set<Modifier>) { self.init(appKitFlags: NSEvent.ModifierFlags(CGEventFlags(modifiers))) }

    public var modifiers: Set<Modifier> { Set(Modifier.allCases.lazy.filter { modifier in !isDisjoint(with: Self([modifier])) }) }
}

extension View {
    public func onPointerSample(
        in shape: some Shape = Rectangle(), coordinateSpace: some CoordinateSpaceProtocol = .local, channel: SurfaceInteractionChannel? = nil, isEnabled: Bool = true,
        press: Contact.Rule? = .init(isCancelledByEscape: false), excluding modifiers: EventModifiers = .control, perform: @escaping @MainActor (PointerSample) -> Void = { _ in }
    ) -> some View { modifier(PointerSampling(outline: shape, space: coordinateSpace, channel: channel, isEnabled: isEnabled, press: press, excluding: modifiers, perform: perform)) }
}
