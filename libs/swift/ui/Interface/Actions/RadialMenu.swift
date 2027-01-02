private import CasePathsCore
public import Foundation
internal import MemberwiseInit
internal import OrderedCollections
internal import Pointer
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct RadialMenuLabel: Sendable {
    public enum Icon: Equatable, Sendable {
        case symbol(SymbolSource)
        case region(CGRect)
    }

    @Init(label: "_") public let title: Text
    public var icon: Icon?
    public var role: ButtonRole?
    public var isEmpty: Bool = false
    public var level: Double?
}

public struct RadialMenu<ID: Hashable & Sendable>: View {
    @MainActor public final class Invocation {
        public enum Settlement: Equatable, Sendable {
            case accepted
            case cancelled
            case alreadyEnded
        }

        @MainActor struct Placement {
            let target: AnyHashable
            let value: EditSession<Double>
            let axis: AdjustableAxis

            func matches(_ hold: EditSession<Double>) -> Bool { hold.isCurrent(for: value) && hold.isUndisturbed && Edit.matches(hold.value, value.value) }

            func change(_ next: (Double, NumericScale) -> Double?) -> (from: Double, to: Double)? {
                let from = value.value
                let scale = axis.admitted
                let proposed = scale.isEmpty ? nil : next(from, scale)
                return proposed.flatMap { value in
                    let to = scale.snap(value, bypassingAttraction: true)
                    return value.isFinite && !Edit.matches(from, to) ? (from, to) : nil
                }
            }
        }

        private enum Phase {
            case open
            case adjusting
            case ended
        }

        private enum Adjustment {
            case changed
            case unchanged
            case invalidated
        }

        private let resolve: @MainActor (ID) -> Placement?
        private var phase = Phase.open
        private var targets: [ID: AnyHashable] = [:]
        private var holds: OrderedDictionary<AnyHashable, EditSession<Double>> = [:]

        public init<Target: Hashable>(adjustment: @escaping @MainActor (ID) -> (target: Target, value: EditSession<Double>, axis: AdjustableAxis)?) {
            resolve = { id in adjustment(id).map { Placement(target: AnyHashable($0.target), value: $0.value, axis: $0.axis) } }
        }

        isolated deinit { end(reverting: true) }

        @discardableResult public func end(reverting: Bool) -> Settlement {
            switch exchange(&phase, with: .ended) {
            case .ended: return .alreadyEnded
            case .adjusting: return .cancelled
            case .open: return finish(reverting: reverting)
            }
        }

        @discardableResult public func adjust(_ id: ID, onCancel: @MainActor () -> Void = {}, to next: (Double, NumericScale) -> Double?) -> Bool {
            switch phase {
            case .adjusting, .ended: return false
            case .open:
                phase = .adjusting
                let adjustment = apply(id, to: next)
                switch (phase, adjustment) {
                case (.ended, _):
                    finish(reverting: true)
                    return false
                case (_, .invalidated):
                    phase = .ended
                    finish(reverting: true)
                    onCancel()
                    return false
                case (_, .changed), (_, .unchanged):
                    phase = .open
                    return adjustment == .changed
                }
            }
        }

        var hasEnded: Bool { phase == .ended }

        func placement(of id: ID) -> Placement? { hasEnded ? nil : resolve(id) }

        func canAdjust(_ id: ID) -> Bool { targets[id] != nil || placement(of: id) != nil }

        func holdsUnavailable(in enabled: Set<ID>) -> Bool { targets.keys.contains { !enabled.contains($0) } }

        private func current(_ id: ID, target: AnyHashable) -> Placement? {
            holds[target].flatMap { hold in resolve(id).flatMap { placed in placed.target == target && placed.matches(hold) ? placed : nil } }
        }

        private func apply(_ id: ID, to next: (Double, NumericScale) -> Double?) -> Adjustment {
            switch (targets[id], placement(of: id)) {
            case (nil, nil): return .unchanged
            case (_?, nil): return .invalidated
            case (let target?, let placed?) where placed.target != target: return .invalidated
            case (_, let placed?):
                let held = holds[placed.target]
                let eligible = held.map(placed.matches) != false && !hasEnded
                let change = eligible ? placed.change(next) : nil
                switch (change, phase) {
                case (nil, _): return eligible ? .unchanged : .invalidated
                case (let change?, .adjusting): return write(change, for: id, at: placed, using: held ?? placed.value.claim())
                case (.some, .open), (.some, .ended): return .invalidated
                }
            }
        }

        private func write(_ change: (from: Double, to: Double), for id: ID, at placed: Placement, using hold: EditSession<Double>?) -> Adjustment {
            let target = placed.target
            holds[target] = hold
            targets[id] = target
            switch (hold, current(id, target: target)) {
            case (let hold?, let fresh?) where fresh.axis.admitted == placed.axis.admitted && Edit.matches(hold.value, change.from) && !hasEnded:
                hold.set(change.to)
                return !hasEnded && current(id, target: target) != nil && !Edit.matches(hold.value, change.from) ? .changed : .invalidated
            case (_, _): return .invalidated
            }
        }

        @discardableResult private func finish(reverting: Bool) -> Settlement {
            let accept = !reverting && targets.allSatisfy { id, target in current(id, target: target) != nil }
            targets.removeAll()
            return exchange(&holds, with: [:]).values.reduce(accept ? .accepted : .cancelled) { result, hold in hold.end(reverting: result != .accepted) ? .accepted : .cancelled }
        }
    }

    private let items: [RadialItem<ID>?]
    private let selection: Binding<ID?>?
    private let centerItem: RadialItem<ID>?
    private var center: ID? { centerItem?.isEnabled == true ? centerItem?.id : nil }
    private let ringCount: Int
    private let outline: DirectionalShape
    private let label: @MainActor (ID) -> RadialMenuLabel
    private let invocation: Invocation?
    private let onSelect: @MainActor (ID, Int) -> Void
    private let onCancel: @MainActor () -> Void
    private let presentation: RadialMenuSession<ID>.Opening?

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var inheritedDirection
    private var direction: LayoutDirection { style.layoutDirection ?? inheritedDirection }
    @Environment(\.locale) private var locale
    @State private var local: RadialMenuSession<ID>.Tracking?
    @State private var drag: (id: ID, fraction: Double)?
    @State private var wheel: (id: ID, steps: PixelStepAccumulator)?
    @FocusState private var isFocused: Bool
    @AccessibilityFocusState private var spoken: ID?

    public init(
        items: [RadialItem<ID>?], selection: Binding<ID?>? = nil, invocation: Invocation? = nil, center: RadialItem<ID>? = nil, ringCount: Int = 1, outline: some Shape = Circle(),
        label: @escaping @MainActor (ID) -> RadialMenuLabel, onSelect: @escaping @MainActor (ID, Int) -> Void, onCancel: @escaping @MainActor () -> Void = {}
    ) {
        (self.items, self.selection, self.invocation, self.centerItem) = (items, selection, invocation, center)
        self.ringCount = max(1, ringCount)
        self.outline = DirectionalShape(outline)
        (self.label, self.onSelect, self.onCancel) = (label, onSelect, onCancel)
        presentation = nil
    }

    init(_ opening: RadialMenuSession<ID>.Opening, label: @escaping @MainActor (ID) -> RadialMenuLabel) {
        (presentation, invocation, centerItem, self.label) = (opening, opening.invocation, opening.center, label)
        (items, selection, ringCount, outline) = ([], nil, 1, DirectionalShape(Circle()))
        onSelect = { id, _ in opening.inputs.yield(.activate(id)) }
        onCancel = { opening.inputs.yield(.cancel) }
    }

    private var style: RadialMenuStyle { theme.radialMenu }

    private var tracking: RadialMenuSession<ID>.Tracking {
        let current = presentation?.tracking ?? local ?? RadialMenuSession<ID>.Tracking(items, style: style)
        return selection?.wrappedValue.flatMap { id in current.selected?.id == id ? nil : current.selecting(id) } ?? current
    }

    public var body: some View {
        let current = tracking
        let slots = current.sectors
        let menu = RadialMenuContent(.pointer, outline: outline) {
            ForEach(slots) { slot in button(slot.id, in: current, enabled: slot.isEnabled).radialSector(slot).zIndex(slot.id == current.selected?.id ? 1 : 0) }
        } center: {
            centerView(current)
        }
        let diameter = current.metrics.outerRadius * 2
        let frame = CGRect(origin: .zero, size: CGSize(width: diameter, height: diameter))
        let path = outline.path(in: frame).applying(outline.layoutDirectionBehavior.transform(in: frame, for: direction))
        let interactive = menu.frame(width: diameter, height: diameter).contentShape(outline).background {
            outline.fill(.clear).contentShape(outline).pointerDrag(
                Drag.Configuration(minimumDistance: 0), isEnabled: presentation == nil && isEnabled && (center != nil || slots.contains(where: \.isEnabled)), shouldBegin: { path.contains($0.start) }
            ) { transition in receive(transition, in: current, frame: frame) }
        }.focusable(isEnabled, interactions: .edit).focused($isFocused).defaultFocus($isFocused, true).focusEffectDisabled()
        let arrows = interactive.onMoveCommand { move in
            let heading = move.edge(in: direction).map { RadialMenuSession<ID>.Tracking.degrees(of: $0.outwardNormal) }
            update(drag == nil && isEnabled ? heading.map { current.stepping(toward: $0, hasCenter: center != nil) } ?? current : current)
        }.onFieldKey([.pageUp, .pageDown]) { press in
            let next = current.stepping(rings: press.key == .pageUp ? 1 : -1, limit: ringCount)
            return isEnabled && drag == nil && press.heldModifiers.isEmpty && next.ringIndex != current.ringIndex && update(next)
        }
        let keyed = arrows.onFieldKey([.return, .space, .escape], phases: .down) { press in
            isEnabled && press.heldModifiers.isEmpty && (press.key == .escape ? cancel() : drag == nil && activate(current.selected?.id ?? center, in: current))
        }
        return keyed.environment(\.layoutDirection, direction).onRoutedWheel { delivery in scroll(delivery, over: current.selected?.id) }.escapeAction(isFocused && isEnabled ? cancel : nil)
            .accessibilityElement(children: .contain).onChange(of: spoken) { _, id in update(id.flatMap(current.selecting) ?? (id == center ? current.pointing(at: current.origin) : current)) }
            .onChange(of: items) { previous, items in
                let next = RadialMenuSession<ID>.Tracking(items, style: style)
                let enabled = next.allSectors.filter(\.isEnabled).map(\.id)
                let kept = RovingFocus.reconcile(in: enabled, current: local?.selected?.id, previousOrder: previous.compactMap { $0?.id })
                reconcile(next, enabled: enabled, selection: kept)
            }.onChange(of: style) { reset() }.onChange(of: direction) { reset() }.onChange(of: isEnabled) { reset() }.onDisappear { invocation?.end(reverting: true) }.id(
                invocation.map(ObjectIdentifier.init)
            ).onChange(of: invocation.map(ObjectIdentifier.init)) { clear() }
    }

    // --- [CONTENT]

    @ContentBuilder private func button(_ id: ID, in current: RadialMenuSession<ID>.Tracking, enabled: Bool) -> some View {
        let item = label(id)
        let highlighted = enabled && (current.selected?.id == id || id == center && current.isCentered && isFocused)
        let placed = invocation?.placement(of: id)
        let shape = theme.surfaceShape(style.itemCorners)
        let ring = min(current.ringIndex, ringCount - 1)
        let position = ringCount > 1 && id != center ? Text("Ring \(ring + 1) of \(ringCount)", bundle: .module) : Text(verbatim: "")
        let control = Button(role: item.role) {
            activate(id, in: current)
        } label: {
            Label {
                item.title
            } icon: {
                switch item.icon {
                case .some: RadialMenuSymbol(icon: item.icon, side: style.symbolSize, ratio: 1)
                case nil: item.title.lineLimit(1).minimumScaleFactor(style.minimumLabelScale)
                }
            }.labelStyle(.radialSlot(isSelected: highlighted, isEmpty: item.isEmpty, level: item.level))
        }.buttonStyle(.plain).disabled(!enabled).focusable(false).accessibilityFocused($spoken, equals: id).focusVisibleRing(isFocused: isFocused && highlighted, in: shape).accessibilityAddTraits(
            highlighted ? .isSelected : []
        ).accessibilityValue(placed.map { $0.axis.describe($0.value.value, locale) } ?? position).scaleEffect(highlighted && motionPolicy.permitsMotion ? style.highlightScale.positiveFinite ?? 1 : 1)
            .motionAnimation(style.highlight, value: highlighted)
        switch placed {
        case .some: control.accessibilityAdjustableAction { direction in advance(id, by: direction == .increment ? 1 : -1) }
        case nil: control
        }
    }

    private func centerView(_ current: RadialMenuSession<ID>.Tracking) -> some View {
        let diameter = max(style.minimumCenterDiameter?.nonnegativeFinite ?? theme.spacing.xl, current.metrics.innerRadius * (style.centerRadiusMultiplier.nonnegativeFinite ?? 1))
        return ZStack {
            SwiftUI.Color.clear.surface(style.centerSurface, in: theme.surfaceShape(style.centerCorners)).allowsHitTesting(false)
            switch centerItem {
            case let item?: button(item.id, in: current, enabled: item.isEnabled)
            case nil where ringCount > 1 && current.selected != nil:
                Text("Ring \(min(current.ringIndex, ringCount - 1) + 1)", bundle: .module).font(theme.typography.caption2).foregroundStyle(theme.colors.secondary).monospacedDigit()
            case nil: style.centerSymbol.map { symbol in symbol.resolved.image.font(.system(size: style.centerSymbolSize)).foregroundStyle(theme.colors.secondary).accessibilityHidden(true) }
            }
        }.frame(width: diameter, height: diameter)
    }

    // --- [ADJUSTMENTS]

    @discardableResult private func advance(_ id: ID, by steps: Double) -> Bool {
        isEnabled && invocation?.adjust(id, onCancel: onCancel) { value, scale in scale.neighbor(of: value, by: steps) } == true
    }

    private func scroll(_ delivery: WheelDelivery, over id: ID?) -> Bool {
        switch (delivery, id) {
        case (.packet(let event, _, _, let onset), let id?) where drag == nil && isEnabled && invocation?.canAdjust(id) == true:
            let horizontal = direction == .rightToLeft ? -event.delta.dx : event.delta.dx
            let dominant = abs(horizontal) >= abs(event.delta.dy) ? horizontal : event.delta.dy
            switch event.timing.stage {
            case .impulse:
                wheel = nil
                return event.hasMotion && advance(id, by: dominant.sign == .minus ? -1 : 1)
            case .gesture(.began), .gesture(.changed), .gesture(.ended):
                let size = event.unit == .points ? style.pointsPerStep?.positiveFinite : nil
                let resumes = onset == nil && !event.timing.startsSequence && wheel?.id == id && wheel?.steps.stepSize == size
                wheel = resumes ? wheel : size.flatMap(PixelStepAccumulator.init(stepSize:)).map { (id, $0) }
                let steps = wheel?.steps.accumulate(dominant) ?? (event.hasMotion ? dominant.sign == .minus ? -1 : 1 : 0)
                let consumed = steps == 0 ? wheel != nil : advance(id, by: Double(steps))
                wheel = event.timing.stage == .gesture(.ended) ? nil : wheel
                return consumed
            case .gesture(.cancelled), .momentum, .preview, .ignored:
                wheel = nil
                return false
            }
        case (.packet, _), (.interrupted, _):
            wheel = nil
            return false
        }
    }

    private func receive(_ transition: Drag.Transition, in current: RadialMenuSession<ID>.Tracking, frame: CGRect) {
        switch (transition.phase, transition.sample) {
        case _ where invocation?.hasEnded == true: return
        case (.cancelled, _), (.ended, nil): cancel()
        case (.active, let sample?), (.ended, let sample?):
            wheel = nil
            let sign: CGFloat = direction == .rightToLeft ? -1 : 1
            let delta = CGVector(dx: sign * (sample.location.x - frame.midX), dy: sample.location.y - frame.midY)
            let placement = current.selected.flatMap { sector in invocation?.placement(of: sector.id).map { placed in (id: sector.id, fraction: placed.axis.admitted.fraction(of: placed.value.value)) }
            }
            let start = sample.translation == .zero ? placement : nil
            switch drag ?? start {
            case (let id, let fraction)?:
                let response = theme.adjustment.response(to: sample.modifiers)
                let distance = style.dragDistance?.positiveFinite ?? 2 * current.metrics.radius
                let target = max(0, min(1, fraction + response.factor * Double(sign * sample.delta.width / distance)))
                invocation?.adjust(id, onCancel: onCancel) { _, scale in scale.snap(scale.value(at: target), bypassingAttraction: response.bypassesAttraction) }
                drag = transition.phase == .ended || invocation?.hasEnded == true ? nil : (id, target)
            case nil:
                var next = current.moving(to: CGPoint(x: delta.dx, y: delta.dy))
                let result = transition.phase == .ended ? next.release() : .pending
                finish(result, in: next)
            }
        case (.active, nil), (.idle, _), (.pending, _): drag = nil
        }
    }

    // --- [SELECTION]

    private func reconcile(_ current: RadialMenuSession<ID>.Tracking, enabled: [ID], selection: ID?) {
        let available = Set(enabled + [center].compactMap(\.self))
        let invalidated = drag != nil || invocation?.holdsUnavailable(in: available) == true
        _ = invalidated ? cancel() : update(selection.flatMap(current.selecting) ?? current)
    }

    private func reset() {
        switch (drag, invocation, presentation) {
        case (_, _, .some): return
        case (nil, nil, nil): local = nil
        case (_, _, nil): cancel()
        }
    }

    @discardableResult private func update(_ current: RadialMenuSession<ID>.Tracking) -> Bool {
        switch presentation {
        case let opening?: opening.tracking = current
        case nil:
            local = current
            selection?.commit(current.selected?.id)
        }
        return true
    }

    @discardableResult private func activate(_ id: ID?, in current: RadialMenuSession<ID>.Tracking) -> Bool {
        var next = current
        let result: RadialMenuSession<ID>.Tracking.Disposition =
            switch id {
            case let id? where id == center: .selected(id)
            case let id?: next.receive(.activate(id))
            case nil: next.accept()
            }
        return finish(result, in: next)
    }

    @discardableResult private func finish(_ result: RadialMenuSession<ID>.Tracking.Disposition, in next: RadialMenuSession<ID>.Tracking) -> Bool {
        switch result {
        case .pending: return update(next)
        case .cancelled: return cancel()
        case .selected(let selection):
            switch selection ?? center {
            case let id?:
                let accepted = presentation != nil || (invocation?.end(reverting: false) ?? .accepted) == .accepted
                clear()
                accepted ? onSelect(id, id == center ? 0 : min(next.ringIndex, ringCount - 1)) : onCancel()
                return true
            case nil: return cancel()
            }
        }
    }

    @discardableResult private func cancel() -> Bool {
        let result = presentation == nil ? invocation?.end(reverting: true) : nil
        clear()
        switch result {
        case .alreadyEnded?: return false
        case .accepted?, .cancelled?, nil:
            onCancel()
            return true
        }
    }

    private func clear() {
        selection?.commit(nil)
        (local, drag, wheel) = (nil, nil, nil)
    }
}
