public import AppKit
public import CoreGraphics
public import Foundation
public import Motion
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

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
        let raw = CGVector(dx: (location.x - previous.location.x) / dt, dy: (location.y - previous.location.y) / dt)
        let alpha = CGFloat(smoothing)
        velocity = CGVector(
            dx: velocity.dx + (raw.dx - velocity.dx) * alpha,
            dy: velocity.dy + (raw.dy - velocity.dy) * alpha,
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
    public func onPointerSample(
        coordinateSpace: some CoordinateSpaceProtocol = .local,
        channel: SurfaceInteractionChannel? = nil,
        perform: @escaping @MainActor (PointerSample) -> Void = { _ in },
    ) -> some View {
        modifier(PointerSampleModifier(coordinateSpace: coordinateSpace, explicitChannel: channel, perform: perform))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct PointerSampleModifier<Space: CoordinateSpaceProtocol>: ViewModifier {
    @MainActor
    private final class Tracker {
        var velocityFilter = PointerVelocityFilter()
        var modifiers: EventModifiers = []
        var lastLocation: CGPoint = .zero
        var isInside = false
        var boundsSize: CGSize = .zero
        private weak var activeChannel: SurfaceInteractionChannel?

        func handleModifiers(
            _ updated: EventModifiers,
            isEnabled: Bool,
            channel: SurfaceInteractionChannel?,
            perform: @MainActor (PointerSample) -> Void,
        ) {
            modifiers = updated
            guard isEnabled, isInside else { return }
            emit(
                PointerSample(
                    location: lastLocation,
                    velocity: velocityFilter.velocity,
                    modifiers: updated,
                    pressedButtons: MouseButton.Mask(appKitPressedButtons: NSEvent.pressedMouseButtons),
                    isInside: true,
                ),
                channel: channel,
                perform: perform,
            )
        }

        func handleHover(
            _ phase: HoverPhase,
            isEnabled: Bool,
            channel: SurfaceInteractionChannel?,
            perform: @MainActor (PointerSample) -> Void,
        ) {
            guard isEnabled else {
                clear(channel: channel, perform: perform)
                return
            }
            switch phase {
                case .active(let location):
                    let now = ProcessInfo.processInfo.systemUptime
                    let velocity = velocityFilter.sample(location: location, timestamp: now)
                    lastLocation = location
                    isInside = true
                    emit(
                        PointerSample(
                            location: location,
                            velocity: velocity,
                            modifiers: modifiers,
                            pressedButtons: MouseButton.Mask(appKitPressedButtons: NSEvent.pressedMouseButtons),
                            isInside: true,
                        ),
                        channel: channel,
                        perform: perform,
                    )
                case .ended:
                    clear(channel: channel, perform: perform)
            }
        }

        func clear(
            channel: SurfaceInteractionChannel?,
            perform: @MainActor (PointerSample) -> Void,
        ) {
            let wasInside = isInside
            isInside = false
            velocityFilter.reset()
            if let activeChannel, activeChannel !== channel {
                activeChannel.reset()
            }
            activeChannel = nil
            guard wasInside else { return }
            channel?.reset()
            perform(PointerSample(location: lastLocation, velocity: .zero, modifiers: modifiers, pressedButtons: [], isInside: false))
        }

        private func emit(
            _ sample: PointerSample,
            channel: SurfaceInteractionChannel?,
            perform: @MainActor (PointerSample) -> Void,
        ) {
            if let activeChannel, activeChannel !== channel {
                activeChannel.reset()
            }
            activeChannel = channel
            channel?.update(sample.surfaceInteraction(in: boundsSize))
            perform(sample)
        }
    }

    let coordinateSpace: Space
    let explicitChannel: SurfaceInteractionChannel?
    let perform: @MainActor (PointerSample) -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.surfaceInteractionChannel) private var environmentChannel
    @State private var tracker = Tracker()

    private var targetChannel: SurfaceInteractionChannel? {
        explicitChannel ?? environmentChannel
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGSize.self) { proxy in
                proxy.size.finiteOrZero
            } action: { size in
                tracker.boundsSize = size
            }
            .onModifierKeysChanged(mask: .all, initial: true) { _, updated in
                tracker.handleModifiers(updated, isEnabled: isEnabled, channel: targetChannel, perform: perform)
            }
            .onContinuousHover(coordinateSpace: coordinateSpace) { phase in
                tracker.handleHover(phase, isEnabled: isEnabled, channel: targetChannel, perform: perform)
            }
            .onChange(of: isEnabled) { _, enabled in
                if !enabled { tracker.clear(channel: targetChannel, perform: perform) }
            }
            .onDisappear {
                tracker.clear(channel: targetChannel, perform: perform)
            }
    }
}
