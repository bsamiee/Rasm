internal import AppKit
internal import Charts
internal import Foundation
internal import Interface
internal import Pointer
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor struct ChartGrip<ID: Hashable & Sendable>: Identifiable {
    let handle: ChartHandle<ID>
    let session: EditSession<SIMD2<Double>>
    let adjustment: EditSession<SIMD2<Double>>
    let revision: UUID?
    let value: SIMD2<Double>
    let axes: Axis.Set
    let reversed: Axis.Set
    let shape: AnyShape
    let control: (center: CGPoint, hit: Path)?
    let suggestion: (center: CGPoint, hit: Path)?

    nonisolated var id: ID { handle.id }
    var part: Int? { axes == .horizontal ? handle.tracks.indices.first : axes == .vertical ? handle.tracks.indices.last : nil }
    var parts: Range<Int> { part.map { $0..<($0 + 1) } ?? handle.tracks.indices }
    var isAvailable: Bool { !session.isActive && session.revision == revision }
    var title: Text {
        let first = handle.tracks[parts.lowerBound].title
        return parts.count == 1 ? first : Text("\(first); \(handle.tracks[parts.upperBound - 1].title)", bundle: .module)
    }

    init(_ handle: ChartHandle<ID>, active: Binding<ID?>?, proxy: ChartProxy, mapping: ChartDomains.Mapping, direction: LayoutDirection, size: CGFloat, reach: CGFloat, radius: CGFloat?) {
        self.handle = handle
        func editing(_ point: EditSession<SIMD2<Double>>) -> EditSession<SIMD2<Double>> { active.map { point.editing($0, as: handle.id) } ?? point }
        session = editing(handle.point)
        adjustment = handle.adjustment.map(editing) ?? session
        (revision, value) = (session.revision, session.value)
        (axes, reversed) = handle.directions(for: mapping, in: direction)
        let shape = radius.map { AnyShape(RoundedRectangle(cornerRadius: max(0, $0))) } ?? (handle.edge == nil ? AnyShape(Circle()) : AnyShape(Rectangle()))
        self.shape = shape
        let frames = mapping.frames
        func mark(_ value: SIMD2<Double>, enabled: Bool = true) -> (center: CGPoint, hit: Path)? {
            handle.location(of: value, on: proxy, in: frames, inset: size / 2, direction: direction).map { center in
                let bounds = CGRect(x: center.x - reach / 2, y: center.y - reach / 2, width: reach, height: reach)
                let hit = enabled && frames.includes(center) ? shape.path(in: bounds) : Path()
                return (center, hit.isEmpty || frames.container.contains(bounds) ? hit : hit.intersection(Path(frames.container)))
            }
        }
        control = mark(value, enabled: !axes.isEmpty)
        suggestion = handle.recommendation.flatMap { mark($0.point) }
    }

    func reads(_ center: CGPoint, in frames: ChartPlotFrames, on proxy: ChartProxy) -> Bool { parts.allSatisfy { handle.value(at: center, on: handle.tracks[$0], of: proxy, in: frames) != nil } }
}

@MainActor final class ChartPress<ID: Hashable & Sendable> {
    let source = UUID()
    let contact: Contact
    let grip: ChartGrip<ID>
    let suggestion: ChartGrip<ID>?
    let domains: ChartDomains
    let mapping: ChartDomains.Mapping
    let drag: Drag.Configuration
    private var hold: EditSession<SIMD2<Double>>?
    private var requested: SIMD2<Double>
    private var accepted: SIMD2<Double>
    private var cursor: SIMD2<Double>
    private var bypassesAttraction: Bool
    private var touched = Axis.Set()
    private(set) var hasMoved = false

    init(
        _ contact: Contact, grip: ChartGrip<ID>, center: CGPoint, suggestion: ChartGrip<ID>?, domains: ChartDomains, mapping: ChartDomains.Mapping, drag: Drag.Configuration, metrics: AdjustmentMetrics
    ) {
        (self.contact, self.grip, self.suggestion) = (contact, grip, suggestion)
        (self.domains, self.mapping, self.drag) = (domains, mapping, drag)
        (requested, accepted, cursor) = (grip.value, grip.value, SIMD2(center.x, center.y))
        bypassesAttraction = metrics.response(to: contact.modifiers).bypassesAttraction
    }

    var isPlain: Bool { contact.modifiers.isDisjoint(with: [.command, .control, .shift, .option]) }

    func end(reverting: Bool) {
        domains.end(source)
        hold.take()?.end(reverting: reverting)
    }

    func matches(_ current: ChartGrip<ID>, in proxy: ChartProxy, mapping proposed: ChartDomains.Mapping) -> Bool {
        let owned = hold?.isCurrent(for: current.session) ?? (current.isAvailable && current.revision == grip.revision)
        let stable = current.control != nil && current.handle.edge == grip.handle.edge && current.axes == grip.axes && current.reversed == grip.reversed
        let value = current.session.value
        return owned && stable && mapping.matches(proposed, on: grip.axes)
            && grip.parts.allSatisfy { index in
                let track = current.handle.tracks[index]
                let coordinate = current.handle.coordinate(of: grip.value[index], on: track, in: proxy)
                let origin = grip.control.map { track.axis == .horizontal ? $0.center.x : $0.center.y }
                return value[index] == accepted[index] && track.admitted == grip.handle.tracks[index].admitted && current.handle.matches(grip.handle, on: track, in: mapping)
                    && coordinate.map { $0 + mapping[track.axis].plot.lowerBound } == origin
            }
    }

    func advance(_ sample: Drag.Sample, for current: ChartGrip<ID>, on proxy: ChartProxy, by metrics: AdjustmentMetrics, while owns: () -> Bool) -> Bool {
        hasMoved = hasMoved || sample.translation != .zero
        let next = metrics.response(to: sample.modifiers)
        let travel = SIMD2<Double>(sample.delta.width, sample.delta.height) * next.factor
        let place = mapping.confined(cursor, moving: travel)
        let moved: Axis.Set = [place.x != cursor.x ? .horizontal : [], place.y != cursor.y ? .vertical : []]
        let affected = next.bypassesAttraction == bypassesAttraction ? moved : moved.union(touched)
        let target = CGPoint(x: place.x, y: place.y)
        let prior = grip.parts.count == 2 ? requested : current.session.value
        func proposed(_ index: Int) -> Double {
            switch index {
            case grip.parts:
                let track = current.handle.tracks[index]
                let axis: Axis.Set = track.axis.dimensions.axes
                let raw = affected.contains(axis) ? current.handle.value(at: target, on: track, of: proxy, in: mapping.frames) : nil
                return raw.map { value in
                    let result = track.admitted.snap(value, bypassingAttraction: next.bypassesAttraction)
                    let changes = moved.contains(axis) || result != track.admitted.snap(value, bypassingAttraction: bypassesAttraction)
                    return changes ? result : prior[index]
                } ?? prior[index]
            default: return prior[index]
            }
        }
        let pair = SIMD2<Double>(proposed(0), proposed(1))
        (cursor, bypassesAttraction) = (place, next.bypassesAttraction)
        touched.formUnion(moved)
        switch pair {
        case prior: return true
        default:
            requested = pair
            hold = hold ?? current.session.claim()
            let editor = owns() && hold?.isCurrent(for: current.session) == true ? hold : nil
            editor?.set(pair)
            accepted = current.session.value
            return editor?.isCurrent(for: current.session) == true
        }
    }
}

struct ChartHandles<ID: Hashable & Sendable>: ViewModifier {
    private enum Target: Hashable {
        case grip(ID)
        case recommendation(ID)

        var id: ID {
            switch self {
            case .grip(let id), .recommendation(let id): id
            }
        }
    }

    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.chartDomains) private var inherited
    @Environment(\.chartStyle.inspection) private var style
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @Namespace private var space
    @FocusState private var focus: Target?
    @State private var local = ChartDomains()
    @State private var selected: ID?
    @State private var indicated: Target?
    @State private var press: ChartPress<ID>?
    @State private var clicked: ChartPress<ID>?

    let handles: [ChartHandle<ID>]
    var selection: Binding<ID?>?
    var hovered: Binding<ID?>?
    var active: Binding<ID?>?
    var onEdit: (@MainActor (ID) -> Void)?
    let onClick: @MainActor (ID, EventModifiers, Int) -> Void

    private var domains: ChartDomains { inherited ?? local }
    private var choice: Binding<ID?> { selection ?? $selected }
    private var size: CGFloat { max(style.markSize, theme.spacing.sm) }
    private var reach: CGFloat { size + 2 * max(0, style.handlePadding ?? theme.spacing.xs) }
    private var canHover: Bool { appearsActive && isEnabled && !suppressesPointerHover }
    private var highlight: ID? { canHover ? hovered?.wrappedValue ?? indicated?.id : nil }
    private var order: [ID?] { [choice.wrappedValue, highlight, focus?.id, active?.wrappedValue, press?.grip.id] }

    func body(content: Content) -> some View {
        let limits = ChartDomains.AxisLimits(horizontal: handles.compactMap { $0.limits(on: .horizontal) }, vertical: handles.compactMap { $0.limits(on: .vertical) })
        content.environment(\.chartDomains, domains).chartOverlay { proxy in
            GeometryReader { geometry in ChartPlotFrames(proxy, in: geometry).map { frames in overlay(on: proxy, mapping: ChartDomains.Mapping(proxy, in: frames)) } }
        }.coordinateSpace(.named(space)).onChange(of: limits, initial: true) { domains.limits = limits }.onChange(of: focus) { _, target in
            switch target {
            case .grip(let id) where press == nil && isEnabled:
                choice.commit(id)
                domains.reveal(handles.first { $0.id == id }?.horizontalPosition)
            default: break
            }
        }.onChange(of: choice.wrappedValue) { _, next in clicked = clicked?.grip.id == next ? clicked : nil }.onChange(of: canHover) { hover(nil) }
    }

    private func overlay(on proxy: ChartProxy, mapping: ChartDomains.Mapping) -> some View {
        let grips = handles.map { ChartGrip($0, active: active, proxy: proxy, mapping: mapping, direction: direction, size: size, reach: reach, radius: style.handleCornerRadius) }
        func merging(_ region: Path, _ hit: Path) -> Path { hit.isEmpty ? region : region.union(hit) }
        let controls = grips.lazy.compactMap(\.control?.hit).reduce(Path(), merging)
        let hits = grips.lazy.compactMap(\.suggestion?.hit).reduce(controls, merging)
        let editing = grips.contains { $0.session.isEditing }
        let targets = ChartDomains.Targets(owner: space, path: isEnabled ? hits : Path(), isEditing: editing, isFocused: isEnabled && focus != nil)
        let items: Set<Target> =
            isEnabled
            ? Set(
                grips.flatMap { grip -> [Target] in
                    let control: Target? = grip.control != nil && !grip.axes.isEmpty ? .grip(grip.id) : nil
                    let suggestion: Target? = grip.suggestion?.hit.isEmpty == false ? .recommendation(grip.id) : nil
                    return [control, suggestion].compactMap(\.self)
                }) : []
        let invalid = press.flatMap { current($0, among: grips, on: proxy, mapping: mapping) == nil ? $0 : nil }
        let order = order
        let marks = ZStack {
            ForEach(grips) { grip in
                grip.control.map { mark in control(grip, at: mark.center).zIndex(Double(order.lastIndex(of: grip.id) ?? -1)) }
                grip.suggestion.map { mark in recommendation(grip, at: mark.center, path: mark.hit).zIndex(Double(order.count)) }
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).mask { Path(mapping.frames.container) }
        return marks.accessibilityRotor(Text("Chart Controls", bundle: .module)) { [weak domains, space] in
            ForEach(grips.filter { items.contains(.grip($0.id)) }) { grip in
                AccessibilityRotorEntry(grip.title, id: grip.id, in: space) { [position = grip.handle.horizontalPosition] in domains?.reveal(position) }
            }
        }.overlay { pointer(over: controls, grips: grips, proxy: proxy, mapping: mapping) }.contentShape(.interaction, targets.path).onContinuousHover(coordinateSpace: .named(space)) { phase in
            switch phase {
            case .active(let location) where canHover:
                let hit = hit(at: location, among: grips)
                hover(hit.suggestion.map { .recommendation($0.id) } ?? hit.control.map { .grip($0.id) })
            case .active, .ended: hover(nil)
            }
        }.onChange(of: targets, initial: true) { domains.targets = targets }.onChange(of: invalid?.source) { finish(invalid, reverting: true) }.onChange(of: items) { _, items in
            clicked = clicked.flatMap { items.contains(.grip($0.grip.id)) ? $0 : nil }
            focus = focus.flatMap { items.contains($0) ? $0 : nil }
            hover(indicated.flatMap { items.contains($0) ? $0 : nil })
        }.onDisappear(perform: retire)
    }

    private func retire() {
        let departing = press.take()
        (clicked, focus) = (nil, nil)
        switch domains.targets {
        case let targets? where targets.owner == space:
            domains.targets = nil
            hover(nil)
        default: break
        }
        departing?.end(reverting: true)
    }

    // --- [CONTROLS] --------------------------------------------------------------------

    private func control(_ grip: ChartGrip<ID>, at center: CGPoint) -> some View {
        let focused = focus == .grip(grip.id)
        let selected = choice.wrappedValue == grip.id
        let held = press?.grip.id == grip.id || active?.wrappedValue == grip.id || focused && grip.session.isEditing
        let live = isEnabled && (held || highlight == grip.id)
        let ink = style.handleColor ?? theme.colors.accent
        let accent = ink == theme.colors.accent ? theme.colors.primary : theme.colors.accent
        let background = style.ringColor ?? theme.colors.canvas
        let ring = live ? accent : ink
        let fill = live || selected ? ring : style.handleFill ?? background
        let width = style.ringWidth + (held ? 2 * hairline : live ? hairline : 0)
        let edit: (@MainActor () -> Void)? =
            switch onEdit {
            case let action?: { @MainActor [id = grip.id] in action(id) }
            case nil: nil
            }
        let element = AdjustingElement(session: grip.adjustment, parts: grip.handle.tracks, pointer: .position(), part: grip.part, reversedAxes: grip.reversed, actions: actions(for: grip, edit: edit))
        let symbol = grip.shape.fill(fill).stroke(ring, lineWidth: width).overlay { if selected || live { grip.shape.stroke(background, lineWidth: hairline).padding(max(hairline, style.ringWidth)) } }
            .frame(width: size, height: size).contentShape(.focusEffect, grip.shape)
        return symbol.modifier(element).accessibilityRotorEntry(id: grip.id, in: space).accessibilityAddTraits(selected ? .isSelected : []).focused($focus, equals: .grip(grip.id))
            .focusEffectDisabled().focusVisibleRing(isFocused: focused, in: grip.shape).onFieldKey([.return, .space], phases: .down) { key in
                let action = key.key == .space ? grip.handle.recommendation?.action ?? edit : edit
                return focused && key.heldModifiers.isEmpty && activate(grip, action: action)
            }.disabled(grip.axes.isEmpty).position(center)
    }

    @ContentBuilder private func recommendation(_ grip: ChartGrip<ID>, at center: CGPoint, path: Path) -> some View {
        if let suggestion = grip.handle.recommendation, !path.isEmpty {
            let target = Target.recommendation(grip.id)
            let hit = path.offsetBy(dx: reach / 2 - center.x, dy: reach / 2 - center.y)
            let gap = style.ringWidth + max(hairline, theme.spacing.xxs)
            let diameter = center == grip.control?.center ? size + 2 * gap : size
            Button {
                activate(grip, action: suggestion.action)
            } label: {
                grip.shape.stroke(style.handleColor ?? theme.colors.accent, lineWidth: style.ringWidth).frame(width: diameter, height: diameter).frame(width: reach, height: reach).contentShape(
                    .interaction, hit)
            }.buttonStyle(.plain).accessibilityLabel(suggestion.title).help(suggestion.title).focused($focus, equals: target).focusVisibleRing(isFocused: focus == target, in: grip.shape).pointerStyle(
                .link
            ).onFieldKey([.return], phases: .down) { key in key.heldModifiers.isEmpty && focus == target && activate(grip, action: suggestion.action) }.disabled(!grip.isAvailable || press != nil)
                .position(center)
        }
    }

    private func actions(for grip: ChartGrip<ID>, edit: (@MainActor () -> Void)?) -> [(title: Text, action: @MainActor () -> Void)] {
        func action(_ title: Text, _ perform: @escaping @MainActor () -> Void) -> (Text, @MainActor () -> Void) { (title, { activate(grip, action: perform) }) }
        let reset = grip.handle.reset.map { action($0.title, $0.action) }
        let entry = edit.map { action(Text("Edit Value", bundle: .module), $0) }
        let recommendation = grip.handle.recommendation.map { action($0.title, $0.action) }
        return [reset, entry, recommendation].compactMap(\.self)
    }

    private func available(_ grip: ChartGrip<ID>) -> Bool { isEnabled && press == nil && grip.isAvailable && domains.targets?.owner == space }

    @discardableResult private func activate(_ grip: ChartGrip<ID>?, action: (@MainActor () -> Void)?) -> Bool {
        switch (grip, action) {
        case (let grip?, let action?) where available(grip):
            clicked = nil
            choice.commit(grip.id)
            action()
            return true
        default: return false
        }
    }

    // --- [POINTER] ---------------------------------------------------------------------

    private func pointer(over controls: Path, grips: [ChartGrip<ID>], proxy: ChartProxy, mapping: ChartDomains.Mapping) -> some View {
        var owner = press
        let axes = press?.grip.axes ?? grips.first { $0.id == indicated?.id }?.axes ?? []
        let enabled = isEnabled && (!controls.isEmpty || press != nil)
        let cursor: PointerStyle =
            switch axes {
            case .horizontal: .columnResize
            case .vertical: .rowResize
            default: press == nil ? .grabIdle : .grabActive
            }
        let surface = Color.clear.contentShape(.interaction, controls).accessibilityHidden(true).pointerStyle(cursor)
        return surface.pointerDrag(
            style.handleDrag, coordinateSpace: .named(space), isEnabled: enabled,
            shouldBegin: { contact in
                owner = admit(contact, among: grips, on: proxy, mapping: mapping)
                return owner != nil
            }, onClick: { click($0, among: grips, on: proxy, mapping: mapping) }, onTransition: { move($0, for: owner, among: grips, on: proxy, mapping: mapping) }
        ).allowsHitTesting(enabled).onRoutedWheel(isEnabled: press != nil || clicked != nil, scroll)
    }

    private func hover(_ target: Target?) {
        let shared = hovered?.wrappedValue
        let next = target?.id ?? (shared == indicated?.id ? nil : shared)
        let projected = target == indicated ? shared : next
        $indicated.commit(target)
        hovered?.commit(projected)
    }

    private func hit(at location: CGPoint, among grips: [ChartGrip<ID>]) -> (control: ChartGrip<ID>?, suggestion: ChartGrip<ID>?) {
        let order = order
        func nearest(_ mark: KeyPath<ChartGrip<ID>, (center: CGPoint, hit: Path)?>) -> (grip: ChartGrip<ID>, distance: CGFloat)? {
            let candidates = grips.reversed().lazy.compactMap { grip -> (grip: ChartGrip<ID>, distance: CGFloat)? in
                switch grip[keyPath: mark] {
                case (let center, let hit)? where hit.contains(location): return (grip, hypot(center.x - location.x, center.y - location.y))
                default: return nil
                }
            }
            func priority(_ grip: ChartGrip<ID>) -> Int { order.lastIndex(of: grip.id) ?? -1 }
            return candidates.min { first, next in first.distance == next.distance ? priority(first.grip) > priority(next.grip) : first.distance < next.distance }
        }
        let control = nearest(\.control)
        let suggestion = nearest(\.suggestion).flatMap { $0.distance <= (control?.distance ?? .infinity) && $0.grip.isAvailable ? $0.grip : nil }
        return (control?.grip, suggestion)
    }

    private func admit(_ contact: Contact, among grips: [ChartGrip<ID>], on proxy: ChartProxy, mapping: ChartDomains.Mapping) -> ChartPress<ID>? {
        let hit = hit(at: contact.start, among: grips)
        let candidate = hit.control.flatMap { grip in
            grip.control.flatMap { mark in
                available(grip) && grip.reads(mark.center, in: mapping.frames, on: proxy)
                    ? ChartPress(contact, grip: grip, center: mark.center, suggestion: hit.suggestion, domains: domains, mapping: mapping, drag: style.handleDrag, metrics: theme.adjustment) : nil
            }
        }
        switch candidate {
        case let next? where domains.begin(mapping, for: next.source, on: next.grip.axes):
            press = next
            clicked = clicked.flatMap { prior in
                let interval = contact.timestamp - prior.contact.timestamp
                let same = contact.clickCount == 2 && prior.contact.button == contact.button && interval > 0 && interval <= NSEvent.doubleClickInterval
                return same && current(prior, among: grips, on: proxy, mapping: mapping)?.id == next.grip.id ? prior : nil
            }
            choice.commit(next.grip.id)
            focus = .grip(next.grip.id)
            return press === next ? next : nil
        default: return nil
        }
    }

    private func current(_ held: ChartPress<ID>, among grips: [ChartGrip<ID>], on proxy: ChartProxy, mapping: ChartDomains.Mapping) -> ChartGrip<ID>? {
        let matches = isEnabled && held.domains === domains && domains.targets?.owner == space && held.drag == style.handleDrag
        return matches ? grips.first { $0.id == held.grip.id && held.matches($0, in: proxy, mapping: mapping) } : nil
    }

    private func click(_ contact: Contact, among grips: [ChartGrip<ID>], on proxy: ChartProxy, mapping: ChartDomains.Mapping) {
        switch press {
        case let held? where held.contact == contact:
            let grip = current(held, among: grips, on: proxy, mapping: mapping)
            let prior = clicked.take()
            finish(held, reverting: grip == nil)
            switch (grip, contact.clickCount, held.suggestion) {
            case (let grip?, 1, let target?) where held.isPlain:
                let recommendation = grips.first { candidate in
                    candidate.id == target.id && candidate.revision == target.revision && candidate.handle.edge == target.handle.edge
                        && candidate.handle.recommendation?.point == target.handle.recommendation?.point && candidate.suggestion?.hit.contains(contact.start) == true
                }
                activate(recommendation, action: recommendation?.handle.recommendation?.action)
                clicked = available(grip) ? held : nil
            case (let grip?, 1, _) where grip.handle.reset != nil && !theme.adjustment.reset.isEmpty && contact.modifiers.isSuperset(of: theme.adjustment.reset):
                activate(grip, action: grip.handle.reset?.action)
            case (let grip?, 1, _):
                onClick(grip.id, contact.modifiers, contact.clickCount)
                clicked = held.isPlain && available(grip) ? held : nil
            case (let grip?, _, _) where held.isPlain && prior != nil && available(grip):
                let edit = onEdit ?? { onClick($0, contact.modifiers, contact.clickCount) }
                edit(grip.id)
            default: break
            }
        default: break
        }
    }

    private func move(_ transition: Drag.Transition, for owner: ChartPress<ID>?, among grips: [ChartGrip<ID>], on proxy: ChartProxy, mapping: ChartDomains.Mapping) {
        switch (press === owner ? owner : nil, transition.phase, transition.sample) {
        case (let held?, .cancelled, _): finish(held, reverting: true)
        case (let held?, let phase, let sample?) where sample.startLocation == held.contact.start && sample.timestamp >= held.contact.timestamp:
            let grip = current(held, among: grips, on: proxy, mapping: mapping)
            let accepted = grip.map { held.advance(sample, for: $0, on: proxy, by: theme.adjustment, while: { press === held }) } == true
            switch accepted ? phase : .cancelled {
            case .cancelled: finish(held, reverting: true)
            case .ended where !held.hasMoved: click(held.contact, among: grips, on: proxy, mapping: mapping)
            case .ended: finish(held, reverting: false)
            default: break
            }
        default: break
        }
    }

    private func finish(_ held: ChartPress<ID>?, reverting: Bool) {
        let outgoing = held != nil && press === held ? press.take() : held
        outgoing?.end(reverting: reverting)
    }

    private func scroll(_ delivery: WheelDelivery) -> Bool {
        switch delivery {
        case .packet(let event, _, _, let onset?) where event.hasMotion && !event.timing.isMomentum:
            switch (press, clicked) {
            case (let held?, _) where held.drag.isCancellableByScrollGesture && onset.timing.timestamp >= .seconds(held.contact.timestamp): finish(held, reverting: true)
            case (nil, let click?) where onset.timing.timestamp >= .seconds(click.contact.timestamp): clicked = nil
            default: break
            }
        default: break
        }
        return false
    }
}
