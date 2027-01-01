internal import Charts
internal import Foundation
public import Interface
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor struct ChartHandle<ID: Hashable & Sendable>: Identifiable {
    let id: ID
    let point: EditSession<SIMD2<Double>>
    let tracks: [AdjustableAxis]
    private(set) var edge: Edge?
    private var conversion: (position: @MainActor (Double) -> Double?, value: @MainActor (Double) -> Double?) = ({ $0 }, { $0 })
    let reset: Text?

    init(id: ID, point: EditSession<SIMD2<Double>>, x: AdjustableAxis, y: AdjustableAxis, reset: Text?) {
        (self.id, self.point, self.reset, tracks) = (id, point, reset, [x.along(.horizontal), y.along(.vertical)])
    }

    init(id: ID, value: EditSession<Double>, axis: AdjustableAxis, along edge: Edge, conversion: (position: @MainActor (Double) -> Double?, value: @MainActor (Double) -> Double?), reset: Text?) {
        (self.id, self.edge, self.conversion, self.reset, tracks) = (id, edge, conversion, reset, [axis.along(edge.isHorizontal ? .vertical : .horizontal)])
        point = value.map({ SIMD2(repeating: $0) }, { next, _ in next.x })
    }

    var horizontalPosition: Double? { tracks.first?.axis == .horizontal ? conversion.position(point.value.x) : nil }

    func coordinate(of value: Double, on track: AdjustableAxis, in proxy: ChartProxy) -> CGFloat? {
        conversion.position(value).flatMap { place in proxy.coordinate(of: place, on: track.axis) }.flatMap { place in place.isFinite ? place : nil }
    }

    func location(of value: SIMD2<Double>, on proxy: ChartProxy, in frames: ChartPlotFrames, inset: CGFloat, direction: LayoutDirection) -> CGPoint? {
        coordinate(of: value.x, on: tracks[0], in: proxy).flatMap { first in
            switch edge {
            case let edge?: frames.anchor(first, on: tracks[0].axis, inset: inset, at: edge, direction: direction)
            case nil: coordinate(of: value.y, on: tracks[1], in: proxy).map { frames.location(of: CGPoint(x: first, y: $0)) }
            }
        }
    }

    func value(at cursor: CGPoint, on track: AdjustableAxis, of proxy: ChartProxy, in frames: ChartPlotFrames) -> Double? {
        let local = frames.plotPoint(at: cursor)
        let value = proxy.value(at: track.axis == .horizontal ? local.x : local.y, on: track.axis, as: Double.self).flatMap { place in conversion.value(place) }
        return value.flatMap { value in value.isFinite ? value : nil }
    }

    func directions(for mapping: ChartDomains.Mapping, in direction: LayoutDirection) -> (axes: Axis.Set, reversed: Axis.Set) {
        tracks.reduce((axes: Axis.Set(), reversed: Axis.Set())) { directions, track in
            let settings = mapping.marks[track.axis, default: []].lazy.compactMap { mark in
                conversion.value(mark.value).flatMap { setting in setting.isFinite ? (setting: setting, place: mark.coordinate) : nil }
            }
            switch (settings.first, settings.last) {
            case (let first?, let last?) where track.admitted.canMove && first.setting != last.setting && first.place != last.place:
                let axis: Axis.Set = track.axis == .horizontal ? .horizontal : .vertical
                let increases = (first.setting < last.setting) == (first.place < last.place)
                let reversed = increases == (axis == .vertical || direction == .rightToLeft)
                return (directions.axes.union(axis), directions.reversed.union(reversed ? axis : []))
            default: return directions
            }
        }
    }
}

@MainActor @Observable final class ChartDomains {
    struct AxisLimits: Equatable {
        var horizontal: [NumericScale] = []
        var vertical: [NumericScale] = []

        func fitted(_ values: some Collection<Double>, on axis: Axis, suggesting suggestion: ClosedRange<Double>?) -> ClosedRange<Double>? {
            let stated = axis == .horizontal ? horizontal : vertical
            let scales = stated.lazy.filter { !$0.isEmpty }
            let finite = values.lazy.filter(\.isFinite)
            return stated.isEmpty
                ? nil
                : finite.extent.map { held -> ClosedRange<Double> in
                    let (least, most) = (held.lowerBound, held.upperBound)
                    let hinted = suggestion ?? held
                    lazy var inside = finite.filter { $0 > least && $0 < most }.extent
                    let step = least == most ? scales.map(\.increment).min() ?? 0 : nil
                    let floor = scales.map(\.range.lowerBound).min() ?? least
                    let ceiling = scales.map(\.range.upperBound).max() ?? most
                    let before = step ?? (inside?.lowerBound ?? most) - least
                    let after = step ?? most - (inside?.upperBound ?? least)
                    let low = hinted.lowerBound < least ? hinted.lowerBound : min(least, max(floor, least - before))
                    let high = hinted.upperBound > most ? hinted.upperBound : max(most, min(ceiling, most + after))
                    return (low...high).widened
                } ?? suggestion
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

        var limits: (lower: SIMD2<Double>, upper: SIMD2<Double>) {
            func interval(on axis: Axis) -> ClosedRange<CGFloat> {
                let window = frames.interval(on: axis)
                return marks[axis, default: []].lazy.map(\.coordinate).extent?.clamped(to: window) ?? window
            }
            let (x, y) = (interval(on: .horizontal), interval(on: .vertical))
            let origin = SIMD2<Double>(frames.plot.minX, frames.plot.minY)
            return (origin + SIMD2(x.lowerBound, y.lowerBound), origin + SIMD2(x.upperBound, y.upperBound))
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
        let drag: Drag.Configuration
        let part: Int?
        let reversed: Axis.Set
        let scales: [NumericScale]
        var revision: UUID?

        var parts: Range<Int> { part.map { $0..<($0 + 1) } ?? scales.indices }
    }

    let source = UUID()
    let handle: ChartHandle<ID>
    let terms: Terms
    let contact: Contact
    let isRepeat: Bool
    let origin: CGPoint
    let initial: SIMD2<Double>
    var hold: EditSession<SIMD2<Double>>?
    private let limits: (lower: SIMD2<Double>, upper: SIMD2<Double>)
    private var cursor: SIMD2<Double>
    private var requested: SIMD2<Double>
    private var factor: Double

    init(_ contact: Contact, on handle: ChartHandle<ID>, under terms: Terms, isRepeat: Bool, origin: CGPoint, factor: Double) {
        (self.contact, self.handle, self.terms, self.isRepeat, self.origin, self.factor) = (contact, handle, terms, isRepeat, origin, factor)
        limits = terms.mapping.limits
        initial = handle.point.value
        (requested, cursor) = (initial, SIMD2(origin.x, origin.y))
    }

    var isPlain: Bool { contact.modifiers.isDisjoint(with: [.command, .control, .shift, .option]) }

    func proposal(_ sample: Drag.Sample, from center: CGPoint, on proxy: ChartProxy, by metrics: AdjustmentMetrics) -> SIMD2<Double>? {
        let (factor, isBypassed) = metrics.response(to: sample.modifiers)
        let (start, former) = factor == self.factor ? (cursor, requested) : (SIMD2(center.x, center.y), handle.point.value)
        let travel = SIMD2<Double>(sample.delta.width, sample.delta.height) * factor
        let reached = (start + travel).clamped(lowerBound: limits.lower, upperBound: limits.upper)
        let next = start.replacing(with: reached, where: travel .!= .zero)
        let target = CGPoint(x: next.x, y: next.y)
        let moved = next .!= start
        let proposal = terms.parts.reduce(Optional(former)) { pair, index in
            let track = handle.tracks[index]
            let moving = track.axis == .horizontal ? moved[0] : moved[1]
            return moving
                ? pair.flatMap { pair in
                    handle.value(at: target, on: track, of: proxy, in: terms.mapping.frames).map { value in
                        pair.replacing(with: track.admitted.snap(value, bypassingAttraction: isBypassed), where: SIMD2<Int64>(0, 1) .== Int64(index))
                    }
                } : pair
        }
        self.factor = factor
        switch proposal {
        case let pair? where any(moved):
            (cursor, requested) = (next, pair)
            return requested == former && hold != nil ? nil : requested
        default:
            (cursor, requested) = (start, former)
            return nil
        }
    }
}

private struct ChartGrip<ID: Hashable & Sendable>: View {
    @Environment(\.chartStyle.inspection) private var style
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
    private var size: CGFloat { max(style.markSize, theme.spacing.sm) }
    private var reach: CGFloat { size + 2 * max(0, style.handlePadding ?? theme.spacing.xs) }
    private var isHighlighted: Bool { press != nil || hovered == handle.id || selection == handle.id || focus.wrappedValue == handle.id }
    private var shape: AnyShape {
        style.handleCornerRadius.map { radius in AnyShape(RoundedRectangle(cornerRadius: max(0, radius))) } ?? (handle.edge == nil ? AnyShape(Circle()) : AnyShape(Rectangle()))
    }
    private var center: CGPoint? { center(of: handle.point.value) }
    private var terms: ChartPress<ID>.Terms? {
        mapping.flatMap { mapping in
            let (axes, reversed) = handle.directions(for: mapping, in: direction)
            var drag = style.handleDrag
            let part: Int?
            switch axes {
            case _ where !isEnabled || axes.isEmpty: return nil
            case .horizontal: (drag.axisLock, part) = (.horizontal, 0)
            case .vertical: (drag.axisLock, part) = (.vertical, handle.tracks.indices.last)
            default: part = nil
            }
            return ChartPress<ID>.Terms(id: handle.id, mapping: mapping, drag: drag, part: part, reversed: reversed, scales: handle.tracks.map(\.admitted), revision: handle.point.revision)
        }
    }

    private var offer: ChartPress<ID>.Terms? {
        let isHeld = handle.point.isActive || hand?.isDown == true
        return isHeld ? nil : terms.flatMap { terms in domains.accepts(terms.mapping) ? terms : nil }
    }

    // --- [PRESENTATION]

    var body: some View {
        let (center, terms) = (center, terms)
        let clipped = hit(at: center)
        let element = AdjustingElement(
            session: handle.point, parts: handle.tracks, pointer: .position(), part: terms?.part, reversedAxes: terms?.reversed ?? [],
            actions: handle.reset.map { title in [(title: title, action: reset)] } ?? [])
        let isReachable = press != nil || terms != nil && !clipped.isEmpty
        let accent = style.handleColor ?? theme.colors.accent
        shape.fill(isHighlighted ? accent : style.ringColor ?? theme.colors.canvas).overlay { shape.stroke(accent, lineWidth: style.ringWidth) }.frame(width: size, height: size).frame(
            width: reach, height: reach
        ).mask { clipped }.contentShape(.interaction, clipped).onHoverIntent(handle.id, tracking: $hovered, in: clipped).pointerDrag(
            terms?.drag ?? style.handleDrag, coordinateSpace: .named(space), isEnabled: isReachable, shouldBegin: admit, onClick: { _ in finish(isClick: true) }, onTransition: move
        ).onRoutedWheel(scroll).modifier(element).focused(focus, equals: handle.id).disabled(terms == nil).allowsHitTesting(isReachable).position(center ?? .zero).onChange(of: terms, validate)
            .onChange(of: handle.point.value, validate).onChange(of: press.flatMap { press in self.center(of: press.initial) }, validate).onDisappear {
                finish(reverting: true)
                hand = hand?.press.handle.id == handle.id ? nil : hand
                hovered = hovered == handle.id ? nil : hovered
            }
    }

    private func hit(at center: CGPoint?) -> Path {
        switch (mapping?.frames, center) {
        case (let frames?, let center?) where frames.includes(center):
            let window = frames.container.offsetBy(dx: reach / 2 - center.x, dy: reach / 2 - center.y)
            return shape.path(in: CGRect(x: 0, y: 0, width: reach, height: reach)).intersection(Path(window))
        default: return Path()
        }
    }

    private func center(of value: SIMD2<Double>) -> CGPoint? { mapping.flatMap { mapping in handle.location(of: value, on: proxy, in: mapping.frames, inset: size / 2, direction: direction) } }

    // --- [MOVEMENT]

    private func admit(_ contact: Contact) -> Bool {
        switch (offer, center) {
        case (let terms?, let center?) where terms.parts.allSatisfy({ handle.value(at: center, on: handle.tracks[$0], of: proxy, in: terms.mapping.frames) != nil }):
            let isRepeat = contact.clickCount == 2 && hand?.press.terms == terms
            let press = ChartPress(contact, on: handle, under: terms, isRepeat: isRepeat, origin: center, factor: theme.adjustment.response(to: contact.modifiers).factor)
            (hand, selection) = ((press: press, isDown: true), handle.id)
            focus.wrappedValue = isValid(press) ? handle.id : focus.wrappedValue
            validate()
            return self.press === press
        default: return false
        }
    }

    private func isValid(_ press: ChartPress<ID>) -> Bool {
        let point = handle.point
        var expected = press.terms
        expected.revision = press.hold?.revision ?? expected.revision
        let isOwned = press.hold?.isCurrent(for: point) ?? (!point.isActive && point.value == press.initial)
        return isOwned && terms == expected && center(of: press.initial) == press.origin && self.press === press
    }

    private func move(_ transition: Drag.Transition) {
        let held = press
        switch (held, transition.sample, center) {
        case (let press?, let sample?, let center?) where isValid(press): press.proposal(sample, from: center, on: proxy, by: theme.adjustment).map { write($0, from: press) }
        default: ()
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
        case (.packet, .some) where style.handleDrag.isCancellableByScrollGesture: finish(reverting: true)
        case (.packet, nil): hand = hand?.isDown == false ? nil : hand
        default: ()
        }
        return false
    }

    // --- [ENDING]

    private func validate() {
        switch press {
        case let press? where !isValid(press) && self.press === press: finish(reverting: true)
        case .some, nil: ()
        }
    }

    private func finish(reverting: Bool = false, isClick: Bool = false) {
        switch press {
        case let press?:
            hand = nil
            domains.end(press.source)
            press.hold?.end(reverting: reverting)
            let clicked = isClick && offer == press.terms
            switch press.contact.clickCount {
            case 1 where clicked:
                hand = press.isPlain ? (press: press, isDown: false) : hand
                onClick(handle.id, press.contact.modifiers, 1)
            case let count where clicked && press.isRepeat && press.isPlain: onClick(handle.id, press.contact.modifiers, count)
            default: ()
            }
        case nil: ()
        }
    }

    private func reset() {
        switch offer {
        case let terms?:
            (hand, selection) = (nil, terms.id)
            onClick(terms.id, theme.adjustment.reset, 1)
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

    private func scales(on axis: Axis) -> [NumericScale] { handles.lazy.flatMap(\.tracks).compactMap { $0.axis == axis ? $0.admitted : nil } }

    func body(content: Content) -> some View {
        let (active, hover) = (selection ?? $selected, hovered ?? $highlighted)
        let limits = ChartDomains.AxisLimits(horizontal: scales(on: .horizontal), vertical: scales(on: .vertical))
        content.environment(\.chartDomains, domains).chartOverlay { proxy in
            GeometryReader { geometry in
                let mapping = ChartPlotFrames(proxy, in: geometry).map { frames in ChartDomains.Mapping(proxy, in: frames) }
                let order = [active.wrappedValue, hover.wrappedValue, hand?.isDown == true ? hand?.press.handle.id : nil]
                ZStack {
                    ForEach(handles) { handle in
                        ChartGrip(handle: handle, proxy: proxy, mapping: mapping, domains: domains, space: space, focus: $focus, selection: active, hovered: hover, hand: $hand, onClick: onClick)
                            .zIndex(Double(order.lastIndex(of: handle.id) ?? -1))
                    }
                }.frame(width: geometry.size.width, height: geometry.size.height)
            }
        }.coordinateSpace(.named(space)).onChange(of: limits, initial: true) { domains.limits = limits }.onChange(of: focus) { _, id in
            switch handles.first(where: { $0.id == id }) {
            case let handle? where hand?.isDown != true:
                active.wrappedValue = handle.id
                handle.horizontalPosition.map { domains.reveal?($0) }
            default: ()
            }
        }.onChange(of: active.wrappedValue) { _, next in hand = hand?.isDown == false && hand?.press.handle.id != next ? nil : hand }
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

    @MainActor public func chartHandles<Handle: Identifiable>(
        _ handles: some Sequence<Handle>, selection: Binding<Handle.ID?>? = nil, hovered: Binding<Handle.ID?>? = nil,
        editing: @MainActor (Handle) -> (point: EditSession<SIMD2<Double>>, x: AdjustableAxis, y: AdjustableAxis), reset: @MainActor (Handle) -> Text? = { _ in nil },
        onClick: @escaping @MainActor (Handle.ID, EventModifiers, Int) -> Void = { _, _, _ in }
    ) -> some View where Handle.ID: Sendable {
        let grips = handles.map { handle in
            let pair = editing(handle)
            return ChartHandle(id: handle.id, point: pair.point, x: pair.x, y: pair.y, reset: reset(handle))
        }
        return modifier(ChartHandles(handles: grips, selection: selection, hovered: hovered, onClick: onClick))
    }
}
