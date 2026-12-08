public import AppKit
public import Foundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct PressureSample: Equatable, Sendable {
    public let location: CGPoint
    public let pressure: Float
    public let stage: Int
    public let stageTransition: CGFloat
    public let behavior: NSEvent.PressureBehavior
    public let modifiers: NSEvent.ModifierFlags
}

private struct TrackpadIdentity: Hashable {
    let value: any NSObjectProtocol

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.value.isEqual(rhs.value) }
    func hash(into hasher: inout Hasher) { hasher.combine(value.hash) }
}

private struct TrackpadContacts {
    let size: CGSize
    private(set) var identities: Set<TrackpadIdentity> = []
    private(set) var points: [CGPoint] = []
    private(set) var began = false
    private var sum = CGPoint.zero

    init(size: CGSize) {
        self.size = size
    }

    var centroid: CGPoint { CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count)) }

    mutating func append(_ touch: NSTouch, identity: TrackpadIdentity) {
        let position = touch.normalizedPosition
        let point = CGPoint(x: position.x * size.width, y: position.y * size.height)
        identities.insert(identity)
        points.append(point)
        sum.x += point.x
        sum.y += point.y
        began = began || touch.phase.contains(.began)
    }
}

private struct TrackpadContactFrame {
    let device: TrackpadIdentity?
    let contacts: TrackpadContacts
    let origin: CGPoint
}

// --- [SERVICES] --------------------------------------------------------------------------

private final class PressureRecognizer: NSGestureRecognizer {
    // --- [SAMPLE]

    private(set) var sample: NSEvent?
    var minimumStage = 2

    override func location(in view: NSView?) -> NSPoint {
        guard let sample else { return super.location(in: view) }
        let point = sample.locationInWindow
        return view?.convert(point, from: nil) ?? point
    }

    // --- [EVENTS]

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

    // --- [TRANSITIONS]

    private func receive(_ phase: NSEvent.Phase, sample: NSEvent? = nil) {
        guard let next = Self.transition(from: state, phase: phase, stage: sample?.stage, minimumStage: minimumStage) else { return }
        self.sample = next == .began || next == .changed ? sample : nil
        state = next
    }

    private nonisolated static func transition(from state: State, phase: NSEvent.Phase, stage: Int?, minimumStage: Int) -> State? {
        let terminal: State? =
            if phase.contains(.cancelled) {
                .cancelled
            } else if phase.contains(.ended) || stage.map({ $0 <= 0 }) == true {
                .ended
            } else {
                nil
            }
        return switch (state, terminal, stage) {
            case (.possible, .some, _): .failed
            case (.began, let terminal?, _), (.changed, let terminal?, _): terminal
            case (.possible, nil, let stage?) where stage >= minimumStage: .began
            case (.began, nil, .some), (.changed, nil, .some): .changed
            default: nil
        }
    }
}

public final class TrackpadContactView: NSView {
    // --- [LIFETIME]

    private let activationDistance: CGFloat?
    private var contacts: TrackpadContactFrame?
    private weak var lastEvent: NSEvent?

    public init(frame: NSRect = .zero, activationDistanceInTrackpadPoints: CGFloat? = nil) {
        activationDistance = activationDistanceInTrackpadPoints
        super.init(frame: frame)
        configure()
    }

    public required init?(coder: NSCoder) {
        activationDistance = nil
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        allowedTouchTypes = .indirect
        clipsToBounds = true
        setAccessibilityElement(false)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        clearContacts()
        super.viewWillMove(toWindow: newWindow)
    }

    public override func viewDidHide() {
        clearContacts()
        super.viewDidHide()
    }

    private func clearContacts() {
        lastEvent = nil
        guard contacts != nil else { return }
        contacts = nil
        needsDisplay = true
    }

    // --- [TOUCHES]

    public override func touchesBegan(with event: NSEvent) { updateContacts(with: event) }
    public override func touchesMoved(with event: NSEvent) { updateContacts(with: event) }
    public override func touchesEnded(with event: NSEvent) { updateContacts(with: event) }
    public override func touchesCancelled(with event: NSEvent) { updateContacts(with: event) }

    private func updateContacts(with event: NSEvent) {
        guard event !== lastEvent, !isHiddenOrHasHiddenAncestor, event.type == .gesture,
            let window = unsafe self.window, event.window === window
        else { return }
        lastEvent = event
        var devices: [TrackpadIdentity?: TrackpadContacts] = [:]
        var endedObservation = false
        for touch in event.touches(matching: .any, in: self) where touch.type == .indirect {
            let identity = TrackpadIdentity(value: touch.identity)
            if !touch.phase.isDisjoint(with: [.ended, .cancelled]) {
                if contacts?.contacts.identities.contains(identity) == true { endedObservation = true }
                continue
            }
            let size = touch.deviceSize
            guard !touch.isResting, !touch.phase.isDisjoint(with: .touching),
                size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0
            else { continue }
            let device = (touch.device as? any NSObjectProtocol).map(TrackpadIdentity.init(value:))
            devices[device, default: TrackpadContacts(size: size)].append(touch, identity: identity)
        }
        let observation: (key: TrackpadIdentity?, value: TrackpadContacts)?
        if let contacts, let current = devices[contacts.device] {
            observation = (contacts.device, current)
        } else {
            observation = devices.count == 1 ? devices.first : nil
        }
        guard let (device, active) = observation else {
            if endedObservation {
                contacts = nil
                needsDisplay = true
            }
            return
        }
        let origin =
            if let contacts, !active.began, device == contacts.device, active.size == contacts.contacts.size,
                active.identities == contacts.contacts.identities
            {
                contacts.origin
            } else {
                active.centroid
            }
        contacts = TrackpadContactFrame(device: device, contacts: active, origin: origin)
        needsDisplay = true
    }

    // --- [DRAWING]

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let observation = contacts, let context = NSGraphicsContext.current?.cgContext else { return }
        let deviceSize = observation.contacts.size
        let scale = min(bounds.width / deviceSize.width, bounds.height / deviceSize.height)
        guard scale.isFinite, scale > 0 else { return }
        let projection = CGAffineTransform(
            a: scale,
            b: 0,
            c: 0,
            d: scale,
            tx: bounds.midX - deviceSize.width * scale / 2,
            ty: bounds.midY - deviceSize.height * scale / 2,
        )
        let center = observation.contacts.centroid
        let centroid = center.applying(projection)
        let origin = observation.origin.applying(projection)
        let accent = NSColor.controlAccentColor.cgColor
        let foreground = NSColor.labelColor.cgColor
        if let activationDistance, case let radius = activationDistance * scale, radius.isFinite, radius > 0 {
            let distance = hypot(center.x - observation.origin.x, center.y - observation.origin.y)
            context.setStrokeColor(distance >= activationDistance ? accent : foreground)
            context.strokeEllipse(in: CGRect(x: origin.x - radius, y: origin.y - radius, width: 2 * radius, height: 2 * radius))
        }
        context.setFillColor(foreground)
        for point in observation.contacts.points {
            let position = point.applying(projection)
            context.fillEllipse(in: CGRect(x: position.x - 4, y: position.y - 4, width: 8, height: 8))
        }
        context.setStrokeColor(accent)
        context.setLineWidth(2)
        context.move(to: CGPoint(x: centroid.x - 8, y: centroid.y))
        context.addLine(to: CGPoint(x: centroid.x + 8, y: centroid.y))
        context.move(to: CGPoint(x: centroid.x, y: centroid.y - 8))
        context.addLine(to: CGPoint(x: centroid.x, y: centroid.y + 8))
        context.strokePath()
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

extension View {
    @MainActor
    public func onPressureChange(
        minimumStage: Int = 2,
        configuration: NSPressureConfiguration = .init(pressureBehavior: .primaryDefault),
        perform: @escaping @MainActor (PressureSample?) -> Void,
    ) -> some View {
        modifier(PressureTracking(minimumStage: minimumStage, configuration: configuration, perform: perform))
    }
}

private struct PressureTracking: ViewModifier {
    let minimumStage: Int
    let configuration: NSPressureConfiguration
    let perform: @MainActor (PressureSample?) -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @State private var isActive = false

    func body(content: Content) -> some View {
        let acceptsPressure = isEnabled && appearsActive
        content
            .gesture(
                PressureGesture(minimumStage: minimumStage, configuration: configuration, isEnabled: acceptsPressure) { sample in
                    let wasActive = isActive
                    if (sample != nil) != wasActive { isActive = sample != nil }
                    if sample != nil || wasActive { perform(sample) }
                }
            )
            .onChange(of: acceptsPressure) { _, accepts in
                if !accepts { endPressure() }
            }
            .onDisappear(perform: endPressure)
    }

    private func endPressure() {
        guard isActive else { return }
        isActive = false
        perform(nil)
    }
}

private struct PressureGesture: NSGestureRecognizerRepresentable {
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
                    .init(
                        location: context.converter.localLocation,
                        pressure: sample.pressure,
                        stage: sample.stage,
                        stageTransition: sample.stageTransition,
                        behavior: sample.pressureBehavior,
                        modifiers: sample.modifierFlags,
                    )
                )
            case .ended, .cancelled:
                perform(nil)
            default:
                break
        }
    }
}
