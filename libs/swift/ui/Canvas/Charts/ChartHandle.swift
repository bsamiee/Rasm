internal import Charts
internal import Foundation
public import Interface
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor struct ChartHandle<ID: Hashable & Sendable>: Identifiable {
    struct Track {
        let index: Int
        let axis: Axis
        let scale: NumericScale
    }

    let id: ID
    let point: EditSession<SIMD2<Double>>
    let parts: [AdjustableAxis]
    let tracks: [Track]
    var edge: Edge?
    var conversion: (position: @MainActor (Double) -> Double?, value: @MainActor (Double) -> Double?) = ({ $0 }, { $0 })
    var reset: Text?

    init(id: ID, point: EditSession<SIMD2<Double>>, x: AdjustableAxis, y: AdjustableAxis, reset: Text?) {
        (self.id, self.point, self.reset, parts) = (id, point, reset, [x, y.along(.vertical)])
        tracks = [Track(index: 0, axis: .horizontal, scale: x.admitted), Track(index: 1, axis: .vertical, scale: y.admitted)]
    }

    init(id: ID, value: EditSession<Double>, axis: AdjustableAxis, along edge: Edge, conversion: (position: @MainActor (Double) -> Double?, value: @MainActor (Double) -> Double?), reset: Text?) {
        let direction: Axis = edge == .leading || edge == .trailing ? .vertical : .horizontal
        (self.id, self.edge, self.conversion, self.reset, parts) = (id, edge, conversion, reset, [axis.along(direction)])
        point = value.map({ SIMD2(repeating: $0) }, { next, _ in next.x })
        tracks = [Track(index: 0, axis: direction, scale: axis.admitted)]
    }

    var horizontalPosition: Double? { tracks.first { track in track.axis == .horizontal }.flatMap { track in conversion.position(point.value[track.index]) } }

    func coordinate(of value: Double, on track: Track, in proxy: ChartProxy) -> CGFloat? {
        conversion.position(value).flatMap { place in proxy.coordinate(of: place, on: track.axis) }.flatMap { place in place.isFinite ? place : nil }
    }

    func location(of value: SIMD2<Double>, on proxy: ChartProxy, in frames: ChartPlotFrames, inset: CGFloat, direction: LayoutDirection) -> CGPoint? {
        let places = tracks.compactMap { track in coordinate(of: value[track.index], on: track, in: proxy) }
        return switch places.count {
        case tracks.count where edge == nil: frames.location(of: CGPoint(x: places[0], y: places[1]))
        case tracks.count: frames.anchor(places[0], on: tracks[0].axis, inset: inset, at: edge, direction: direction)
        default: nil
        }
    }

    func value(at cursor: CGPoint, on track: Track, of proxy: ChartProxy, in frames: ChartPlotFrames) -> Double? {
        let local = frames.plotPoint(at: cursor)
        let value = proxy.value(at: track.axis == .horizontal ? local.x : local.y, on: track.axis, as: Double.self).flatMap { place in conversion.value(place) }
        return value.flatMap { value in value.isFinite ? value : nil }
    }

    func directions(for mapping: ChartDomains.Mapping, in direction: LayoutDirection) -> (axes: Axis.Set, reversed: Axis.Set) {
        let usable = tracks.compactMap { track -> (axis: Axis.Set, isReversed: Bool)? in
            let settings = mapping.marks[track.axis, default: []].compactMap { mark in
                conversion.value(mark.value).flatMap { setting in setting.isFinite ? (setting: setting, place: mark.coordinate) : nil }
            }
            switch (settings.first, settings.last) {
            case (let first?, let last?) where track.scale.canMove && first.setting != last.setting && first.place != last.place:
                let increases = (first.setting < last.setting) == (first.place < last.place)
                return track.axis == .horizontal ? (.horizontal, increases == (direction == .rightToLeft)) : (.vertical, increases)
            default: return nil
            }
        }
        return (Axis.Set(usable.map(\.axis)), Axis.Set(usable.filter(\.isReversed).map(\.axis)))
    }
}

@MainActor @Observable final class ChartDomains {
    struct AxisLimits: Equatable {
        var horizontal: [NumericScale] = []
        var vertical: [NumericScale] = []

        func fitted(_ values: [Double], on axis: Axis, suggesting suggestion: ClosedRange<Double>?) -> ClosedRange<Double>? {
            let stated = axis == .horizontal ? horizontal : vertical
            let scales: [NumericScale] = stated.filter { scale in !scale.isEmpty }
            let finite = values.lazy.filter(\.isFinite)
            let steps: [Double] = scales.map(\.increment)
            let step: Double = steps.filter { step in step.isFinite && step > 0 }.min() ?? 0
            let observed = finite.extent.map { held -> ClosedRange<Double> in
                let (least, most) = (held.lowerBound, held.upperBound)
                let hinted: ClosedRange<Double> = suggestion.map { hint in min(least, hint.lowerBound)...max(most, hint.upperBound) } ?? held
                let floor: Double = scales.map(\.range.lowerBound).min() ?? least
                let ceiling: Double = scales.map(\.range.upperBound).max() ?? most
                let second: Double? = finite.filter { value in value > least }.min()
                let penultimate: Double? = finite.filter { value in value < most }.max()
                let low: Double = hinted.lowerBound < least ? hinted.lowerBound : min(least, max(floor, least - (second.map { value in value - least } ?? step)))
                let high: Double = hinted.upperBound > most ? hinted.upperBound : max(most, min(ceiling, most + (penultimate.map { value in most - value } ?? step)))
                return (low...high).widened
            }
            return stated.isEmpty ? nil : observed ?? suggestion
        }
    }

    struct Bounds: Equatable {
        let x: ClosedRange<Double>
        let y: ClosedRange<Double>
        let length: Double?
        let leading: Double?
    }

    struct Mapping: Equatable {
        struct Mark: Equatable {
            let value: Double
            let coordinate: CGFloat
        }

        let frames: ChartPlotFrames
        let marks: [Axis: [Mark]]

        init(_ proxy: ChartProxy, in frames: ChartPlotFrames) {
            func marks(over domain: [Double], on axis: Axis) -> [Mark] {
                let ends = domain.filter(\.isFinite)
                let middle = ends.extent?.midpoint
                let inner = middle.flatMap { middle in ends.first.flatMap { first in [first, middle].extent?.midpoint } }
                return [ends.first, inner, middle, ends.last].compactMap(\.self).compactMap { value in
                    proxy.coordinate(of: value, on: axis).flatMap { place in place.isFinite ? Mark(value: value, coordinate: place) : nil }
                }
            }
            self.frames = frames
            self.marks = [.horizontal: marks(over: proxy.xDomain(dataType: Double.self), on: .horizontal), .vertical: marks(over: proxy.yDomain(dataType: Double.self), on: .vertical)]
        }

        func confined(_ point: CGPoint) -> CGPoint {
            func held(_ coordinate: CGFloat, on axis: Axis) -> CGFloat {
                let window = frames.interval(on: axis)
                let limits = marks[axis, default: []].map(\.coordinate).extent.map { track in track.clamped(to: window) } ?? window
                return min(limits.upperBound, max(limits.lowerBound, coordinate))
            }
            let local = frames.plotPoint(at: point)
            return frames.location(of: CGPoint(x: held(local.x, on: .horizontal), y: held(local.y, on: .vertical)))
        }
    }

    var limits = AxisLimits()
    private var lease: (owner: UUID, bounds: Bounds?)?

    @ObservationIgnored private var measured: (mapping: Mapping?, bounds: Bounds)?
    @ObservationIgnored private(set) var reveal: (@MainActor (Double) -> Void)?

    var held: Bounds? { lease?.bounds }

    func measure(_ mapping: Mapping?, bounds: Bounds, reveal: @escaping @MainActor (Double) -> Void) { (measured, self.reveal) = ((mapping, bounds), reveal) }

    func accepts(_ mapping: Mapping) -> Bool { lease == nil && (measured == nil || measured?.mapping == mapping) }

    func begin(_ mapping: Mapping, for id: UUID) -> Bool {
        let isAccepted = accepts(mapping)
        lease = isAccepted ? (owner: id, bounds: measured?.bounds) : lease
        return isAccepted
    }

    func end(_ id: UUID) { lease = lease?.owner == id ? nil : lease }
}

@MainActor private final class ChartPress<ID: Hashable & Sendable> {
    struct Terms: Equatable {
        let id: ID
        let mapping: ChartDomains.Mapping
        let axes: Axis.Set
        let scales: [NumericScale]
        let revision: UUID?
    }

    let source = UUID()
    let handle: ChartHandle<ID>
    let terms: Terms
    let contact: Contact
    let isRepeat: Bool
    let origin: CGPoint
    let initial: SIMD2<Double>
    var hold: EditSession<SIMD2<Double>>?
    private var cursor: CGPoint
    private var requested: SIMD2<Double>
    private var factor: Double

    init(_ contact: Contact, on handle: ChartHandle<ID>, under terms: Terms, isRepeat: Bool, origin: CGPoint, factor: Double) {
        (self.contact, self.handle, self.terms, self.isRepeat, self.origin, self.factor) = (contact, handle, terms, isRepeat, origin, factor)
        (initial, requested, cursor) = (handle.point.value, handle.point.value, origin)
    }

    var isPlain: Bool { contact.modifiers.isDisjoint(with: [.command, .control, .shift, .option]) }

    func proposal(_ sample: Drag.Sample, from center: CGPoint, on proxy: ChartProxy, by metrics: AdjustmentMetrics) -> SIMD2<Double>? {
        let factor = metrics.factor(for: sample.modifiers)
        let (start, former) = factor == self.factor ? (cursor, requested) : (center, handle.point.value)
        let travel = SIMD2<Double>(sample.delta.width, sample.delta.height) * factor
        let reached = terms.mapping.confined(CGPoint(x: Double(start.x) + travel.x, y: Double(start.y) + travel.y))
        let next = CGPoint(x: travel.x == 0 ? start.x : reached.x, y: travel.y == 0 ? start.y : reached.y)
        let moved = handle.tracks.filter { track in track.axis == .horizontal ? next.x != start.x : next.y != start.y }
        let isBypassed = metrics.bypassesAttraction(for: sample.modifiers)
        let values = moved.compactMap { track -> (index: Int, value: Double)? in
            handle.value(at: next, on: track, of: proxy, in: terms.mapping.frames).map { value in (track.index, track.scale.snap(value, bypassingAttraction: isBypassed)) }
        }
        let isRead = !moved.isEmpty && values.count == moved.count
        let pair = isRead ? SIMD2(values.first { $0.index == 0 }?.value ?? former.x, values.first { $0.index == 1 }?.value ?? former.y) : former
        (self.factor, requested, cursor) = (factor, pair, isRead ? next : start)
        return isRead && (pair != former || hold == nil) ? pair : nil
    }
}

private struct ChartGrip<ID: Hashable & Sendable>: View {
    @Environment(\.chartStyle) private var style
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var direction
    @Environment(\.theme) private var theme

    let handle: ChartHandle<ID>
    let proxy: ChartProxy
    let mapping: ChartDomains.Mapping?
    let domains: ChartDomains
    let space: Namespace.ID
    let focus: FocusState<ID?>.Binding

    @Binding var selection: ID?
    @Binding var hovered: ID?
    @Binding var hand: (press: ChartPress<ID>, isDown: Bool)?

    let onClick: @MainActor (ID, EventModifiers, Int) -> Void

    private var press: ChartPress<ID>? { hand.flatMap { hand in hand.isDown && hand.press.handle.id == handle.id ? hand.press : nil } }
    private var size: CGFloat { max(style.inspectionMarkSize, theme.spacing.sm) }
    private var reach: CGFloat { size + 2 * max(0, style.handlePadding ?? theme.spacing.xs) }
    private var isHighlighted: Bool { press != nil || hovered == handle.id || selection == handle.id || focus.wrappedValue == handle.id }
    private var shape: AnyShape {
        style.handleCornerRadius.map { radius in AnyShape(RoundedRectangle(cornerRadius: max(0, radius))) } ?? (handle.edge == nil ? AnyShape(Circle()) : AnyShape(Rectangle()))
    }
    private var center: CGPoint? { center(of: handle.point.value) }
    private var directions: (axes: Axis.Set, reversed: Axis.Set)? { mapping.map { mapping in handle.directions(for: mapping, in: direction) } }

    private var terms: ChartPress<ID>.Terms? {
        let axes: Axis.Set = isEnabled ? directions?.axes ?? [] : []
        return axes.isEmpty ? nil : mapping.map { mapping in ChartPress<ID>.Terms(id: handle.id, mapping: mapping, axes: axes, scales: handle.tracks.map(\.scale), revision: handle.point.revision) }
    }

    private var offer: ChartPress<ID>.Terms? {
        let isHeld = handle.point.isActive || hand.map { hand in hand.press.hold != nil } == true
        return isHeld ? nil : terms.flatMap { terms in domains.accepts(terms.mapping) ? terms : nil }
    }

    // --- [PRESENTATION]

    var body: some View {
        let (clipped, terms) = (hit, terms)
        let (lock, lane): (Drag.AxisLock, Int?) =
            switch terms?.axes {
            case Axis.Set.horizontal?: (.horizontal, 0)
            case Axis.Set.vertical?: (.vertical, 1)
            default: (.free, nil)
            }
        let element = AdjustingElement(
            session: handle.point, parts: handle.parts, pointer: .position(), part: handle.edge == nil ? lane : 0, reversedAxes: directions?.reversed ?? [],
            actions: handle.reset.map { title in [(title: title, action: reset)] } ?? [])
        let isReachable = press != nil || terms != nil && !clipped.isEmpty
        let accent = style.handleColor ?? theme.colors.accent
        shape.fill(isHighlighted ? accent : style.ringColor ?? theme.colors.canvas).overlay { shape.stroke(accent, lineWidth: style.inspectionRingWidth) }.frame(width: size, height: size).frame(
            width: reach, height: reach
        ).mask { clipped }.contentShape(.interaction, clipped).onHoverIntent(handle.id, tracking: $hovered, in: clipped).pointerDrag(
            Drag.Configuration(axisLock: lock), coordinateSpace: .named(space), isEnabled: isReachable, shouldBegin: admit, onClick: { _ in finish(isClick: true) }, onTransition: move
        ).onRoutedWheel(scroll).modifier(element).focused(focus, equals: handle.id).disabled(terms == nil).allowsHitTesting(isReachable).position(center ?? .zero).onChange(
            of: focus.wrappedValue == handle.id
        ) { _, isFocused in
            selection = isFocused ? handle.id : selection
            switch handle.horizontalPosition {
            case let place? where isFocused && press == nil: domains.reveal?(place)
            case .some, nil: ()
            }
        }.onChange(of: terms, validate).onChange(of: handle.point.value, validate).onChange(of: press.flatMap { press in center(of: press.initial) }, validate).onDisappear {
            finish(reverting: true)
            hand = hand?.press.handle.id == handle.id ? nil : hand
            hovered = hovered == handle.id ? nil : hovered
        }
    }

    private var hit: Path {
        let corner = mapping.flatMap { mapping in center.flatMap { center in mapping.frames.includes(center) ? CGPoint(x: center.x - reach / 2, y: center.y - reach / 2) : nil } }
        let window = corner.flatMap { corner in mapping?.frames.container.offsetBy(dx: -corner.x, dy: -corner.y) }
        return window.map { window in shape.path(in: CGRect(x: 0, y: 0, width: reach, height: reach)).intersection(Path(window)) } ?? Path()
    }

    private func center(of value: SIMD2<Double>) -> CGPoint? { mapping.flatMap { mapping in handle.location(of: value, on: proxy, in: mapping.frames, inset: size / 2, direction: direction) } }

    // --- [MOVEMENT]

    private func admit(_ contact: Contact) -> Bool {
        let (offer, center) = (offer, center)
        let pressed = offer.flatMap { terms in
            center.flatMap { center -> ChartPress<ID>? in
                let isReadable = handle.tracks.allSatisfy { track in handle.value(at: center, on: track, of: proxy, in: terms.mapping.frames) != nil }
                let isRepeat = contact.clickCount == 2 && hand?.press.terms == terms
                return isReadable ? ChartPress(contact, on: handle, under: terms, isRepeat: isRepeat, origin: center, factor: theme.adjustment.factor(for: contact.modifiers)) : nil
            }
        }
        return pressed.map { press in
            (hand, selection) = ((press: press, isDown: true), handle.id)
            focus.wrappedValue = isValid(press) ? handle.id : focus.wrappedValue
            validate()
            return self.press === press
        } ?? false
    }

    private func isValid(_ press: ChartPress<ID>) -> Bool {
        let (point, terms) = (handle.point, terms)
        let isUntouched = !point.isActive && point.value == press.initial && point.revision == press.terms.revision
        let isOwned = self.press === press && press.hold.map { hold in hold.isCurrent(for: point) } ?? isUntouched
        return isOwned && terms?.mapping == press.terms.mapping && terms?.scales == press.terms.scales && center(of: press.initial) == press.origin
    }

    private func move(_ transition: Drag.Transition) {
        validate()
        let held = press
        let proposal = held.flatMap { press in transition.sample.flatMap { sample in center.flatMap { center in press.proposal(sample, from: center, on: proxy, by: theme.adjustment) } } }
        switch (held, proposal) {
        case (let press?, let value?): write(value, from: press)
        case (_, _): ()
        }
        validate()
        switch transition.phase {
        case .ended where held === press: finish()
        case .cancelled where held === press: finish(reverting: true)
        case _: ()
        }
    }

    private func write(_ value: SIMD2<Double>, from press: ChartPress<ID>) {
        let accepted = self.press === press && (press.hold != nil || domains.begin(press.terms.mapping, for: press.source))
        let hold = accepted ? press.hold ?? press.handle.point.claim() : nil
        switch hold {
        case let hold? where self.press === press && hold.isCurrent(for: handle.point):
            press.hold = hold
            hold.set(value)
        default:
            domains.end(press.source)
            hold?.end(reverting: true)
            hand = self.press === press ? nil : hand
        }
    }

    private func scroll(_ delivery: WheelDelivery) -> Bool {
        switch (delivery, press) {
        case (.packet, .some): finish(reverting: true)
        case (.packet, nil): hand = hand?.isDown == false ? nil : hand
        default: ()
        }
        return false
    }

    // --- [ENDING]

    private func validate() {
        switch press {
        case let press? where !isValid(press): finish(reverting: true)
        case .some, nil: ()
        }
    }

    private func finish(reverting: Bool = false, isClick: Bool = false) {
        switch press {
        case let press?:
            hand = nil
            domains.end(press.source)
            press.hold?.end(reverting: reverting)
            let (count, isClicked) = (press.contact.clickCount, isClick && offer == press.terms)
            hand = isClicked && count == 1 && press.isPlain ? (press: press, isDown: false) : hand
            switch count {
            case 1 where isClicked, _ where isClicked && press.isRepeat && press.isPlain: onClick(handle.id, press.contact.modifiers, count)
            case _: ()
            }
        case nil: ()
        }
    }

    private func reset() {
        switch offer {
        case .some where hand?.isDown != true:
            (hand, selection) = (nil, handle.id)
            onClick(handle.id, .option, 1)
        default: ()
        }
    }
}

private struct ChartEditor<Value: Equatable>: ViewModifier {
    @Edited var value: Value
    let handle: @MainActor (EditSession<Value>) -> ChartHandle<Int>
    let onClick: @MainActor (EventModifiers, Int) -> Void

    func body(content: Content) -> some View { content.modifier(ChartHandles(handles: [handle($value)]) { _, modifiers, count in onClick(modifiers, count) }) }
}

private struct ChartHandles<ID: Hashable & Sendable>: ViewModifier {
    @Namespace private var space

    @FocusState private var focus: ID?

    @State private var domains = ChartDomains()
    @State private var selected: ID?
    @State private var highlighted: ID?
    @State private var hand: (press: ChartPress<ID>, isDown: Bool)?

    let handles: [ChartHandle<ID>]
    var selection: Binding<ID?>?
    var hovered: Binding<ID?>?
    let onClick: @MainActor (ID, EventModifiers, Int) -> Void

    func body(content: Content) -> some View {
        let (active, hover) = (selection ?? $selected, hovered ?? $highlighted)
        let tracks = handles.flatMap(\.tracks)
        let limits = ChartDomains.AxisLimits(horizontal: tracks.filter { $0.axis == .horizontal }.map(\.scale), vertical: tracks.filter { $0.axis == .vertical }.map(\.scale))
        content.environment(\.chartDomains, domains).chartOverlay { proxy in
            GeometryReader { geometry in
                let mapping = ChartPlotFrames(proxy, in: geometry).map { frames in ChartDomains.Mapping(proxy, in: frames) }
                ZStack {
                    ForEach(handles) { handle in
                        let rank = [active.wrappedValue, hover.wrappedValue, hand?.isDown == true ? hand?.press.handle.id : nil].lastIndex(of: handle.id) ?? -1
                        ChartGrip(handle: handle, proxy: proxy, mapping: mapping, domains: domains, space: space, focus: $focus, selection: active, hovered: hover, hand: $hand, onClick: onClick)
                            .zIndex(Double(rank))
                    }
                }.frame(width: geometry.size.width, height: geometry.size.height)
            }
        }.coordinateSpace(.named(space)).onChange(of: limits, initial: true) { domains.limits = limits }.onChange(of: active.wrappedValue) { _, next in
            hand = hand?.isDown == false && hand?.press.handle.id != next ? nil : hand
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry var chartDomains: ChartDomains? }

extension View {
    @MainActor public func chartHandle(
        editing point: some EditSource<SIMD2<Double>>, x: AdjustableAxis, y: AdjustableAxis, reset: Text? = nil, onClick: @escaping @MainActor (EventModifiers, Int) -> Void = { _, _ in }
    ) -> some View { modifier(ChartEditor(value: Edited(point), handle: { ChartHandle(id: 0, point: $0, x: x, y: y, reset: reset) }, onClick: onClick)) }

    @MainActor public func chartHandle(
        editing value: some EditSource<Double>, axis: AdjustableAxis, along edge: Edge,
        conversion: (position: @MainActor (Double) -> Double?, value: @MainActor (Double) -> Double?) = ({ $0 }, { $0 }), reset: Text? = nil,
        onClick: @escaping @MainActor (EventModifiers, Int) -> Void = { _, _ in }
    ) -> some View { modifier(ChartEditor(value: Edited(value), handle: { ChartHandle(id: 0, value: $0, axis: axis, along: edge, conversion: conversion, reset: reset) }, onClick: onClick)) }

    @MainActor package func chartHandles<Handles: RandomAccessCollection>(
        _ handles: Handles, selection: Binding<Handles.Element.ID?>, hovered: Binding<Handles.Element.ID?>,
        editing: @escaping @MainActor (Handles.Element) -> (point: EditSession<SIMD2<Double>>, x: AdjustableAxis, y: AdjustableAxis), reset: @MainActor (Handles.Element) -> Text? = { _ in nil },
        onClick: @escaping @MainActor (Handles.Element.ID, EventModifiers, Int) -> Void
    ) -> some View where Handles.Element: Identifiable, Handles.Element.ID: Sendable {
        let grips = handles.map { handle in
            let pair = editing(handle)
            return ChartHandle(id: handle.id, point: pair.point, x: pair.x, y: pair.y, reset: reset(handle))
        }
        return modifier(ChartHandles(handles: grips, selection: selection, hovered: hovered, onClick: onClick))
    }
}
