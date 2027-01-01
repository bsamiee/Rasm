internal import Charts
internal import Desktop
internal import Foundation
public import Interface
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public struct ChartHandle<ID: Hashable & Sendable>: Identifiable {
    public let id: ID
    let point: EditSession<SIMD2<Double>>
    let tracks: [AdjustableAxis]
    private(set) var edge: Edge?
    private var conversion: (position: @MainActor (Double) -> Double?, value: @MainActor (Double) -> Double?) = ({ $0 }, { $0 })
    let reset: Text?
    let recommendation: (point: SIMD2<Double>, title: Text, action: @MainActor () -> Void)?

    public init(
        id: ID, point: EditSession<SIMD2<Double>>, x: AdjustableAxis, y: AdjustableAxis, reset: Text? = nil, recommendation: (point: SIMD2<Double>, title: Text, action: @MainActor () -> Void)? = nil
    ) {
        (self.id, self.point, self.reset, tracks) = (id, point, reset, [x.along(.horizontal), y.along(.vertical)])
        self.recommendation = recommendation
    }

    public init(
        id: ID, value: EditSession<Double>, axis: AdjustableAxis, along edge: Edge, conversion: (position: @MainActor (Double) -> Double?, value: @MainActor (Double) -> Double?) = ({ $0 }, { $0 }),
        reset: Text? = nil, recommendation: (value: Double, title: Text, action: @MainActor () -> Void)? = nil
    ) {
        (self.id, self.edge, self.conversion, self.reset, tracks) = (id, edge, conversion, reset, [axis.along(edge.isHorizontal ? .vertical : .horizontal)])
        point = value.map({ SIMD2(repeating: $0) }, { next, _ in next.x })
        self.recommendation = recommendation.map { (SIMD2(repeating: $0.value), $0.title, $0.action) }
    }

    var horizontalPosition: Double? { tracks.first?.axis == .horizontal ? conversion.position(point.value.x) : nil }

    func limits(on axis: Axis) -> NumericScale? {
        let scale = tracks.first { $0.axis == axis && $0.admitted.canMove }?.admitted
        switch (edge, scale) {
        case (.some, let scale?):
            let endpoints = [scale.range.lowerBound, scale.range.upperBound].compactMap { conversion.position($0) }.filter(\.isFinite)
            return endpoints.count == 2 ? endpoints.extent.map { $0 == scale.range ? scale : NumericScale(in: $0) } : nil
        default: return scale
        }
    }

    func coordinate(of value: Double, on track: AdjustableAxis, in proxy: ChartProxy) -> CGFloat? {
        conversion.position(value).flatMap { place in place.isFinite ? proxy.coordinate(of: place, on: track.axis) : nil }.flatMap { place in place.isFinite ? place : nil }
    }

    func location(of value: SIMD2<Double>, on proxy: ChartProxy, in frames: ChartPlotFrames, inset: CGFloat, direction: LayoutDirection) -> CGPoint? {
        switch edge {
        case let edge?:
            let track = tracks[0]
            return coordinate(of: value.x, on: track, in: proxy).map { frames.anchor($0, on: track.axis, inset: inset, at: edge, direction: direction) }
        case nil:
            let point = value.x.isFinite && value.y.isFinite ? proxy.position(for: (value.x, value.y)) : nil
            return point.flatMap { $0.isFinite ? frames.location(of: $0) : nil }
        }
    }

    func value(at cursor: CGPoint, on track: AdjustableAxis, of proxy: ChartProxy, in frames: ChartPlotFrames) -> Double? {
        let local = frames.plotPoint(at: cursor)
        let value = proxy.value(at: track.axis == .horizontal ? local.x : local.y, on: track.axis, as: Double.self).flatMap { place in place.isFinite ? conversion.value(place) : nil }
        return value.flatMap { value in value.isFinite ? value : nil }
    }

    func directions(for mapping: ChartDomains.Mapping, in direction: LayoutDirection) -> (axes: Axis.Set, reversed: Axis.Set) {
        tracks.reduce((axes: Axis.Set(), reversed: Axis.Set())) { directions, track in
            let settings = mapping[track.axis].values.lazy.compactMap { conversion.value($0) }.filter(\.isFinite)
            switch (settings.first, settings.last) {
            case (let first?, let last?) where track.admitted.canMove && first != last:
                let axis: Axis.Set = track.axis == .horizontal ? .horizontal : .vertical
                let reversed = (first < last) == (axis == .vertical || direction == .rightToLeft)
                return (directions.axes.union(axis), directions.reversed.union(reversed ? axis : []))
            default: return directions
            }
        }
    }

    func matches(_ previous: Self, on track: AdjustableAxis, in mapping: ChartDomains.Mapping) -> Bool {
        edge == nil || mapping[track.axis].values.allSatisfy { conversion.value($0) == previous.conversion.value($0) }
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
        struct Scale: Equatable {
            let plot: ClosedRange<CGFloat>
            let visible: ClosedRange<CGFloat>
            let interval: ClosedRange<CGFloat>
            let values: [Double]

            init(_ domain: [Double], along axis: Axis, in frames: ChartPlotFrames, on proxy: ChartProxy) {
                let ends: [Double] = [domain.first, domain.last].compactMap { $0 }
                let places = ends.filter(\.isFinite).compactMap { proxy.coordinate(of: $0, on: axis) }.filter(\.isFinite)
                let window = frames.interval(on: axis)
                let span = places.extent?.clamped(to: window) ?? window
                let (low, high) = (span.lowerBound, span.upperBound)
                let middle: CGFloat = (low + high) / 2
                let samples: [CGFloat] = [low, (low + middle) / 2, middle, (middle + high) / 2, high]
                plot = axis == .horizontal ? frames.plot.minX...frames.plot.maxX : frames.plot.minY...frames.plot.maxY
                visible = window
                interval = span
                values = samples.compactMap { proxy.value(at: $0, on: axis, as: Double.self) }.filter(\.isFinite)
            }
        }

        let frames: ChartPlotFrames
        let horizontal: Scale
        let vertical: Scale

        init(_ proxy: ChartProxy, in frames: ChartPlotFrames) {
            self.frames = frames
            horizontal = Scale(proxy.xDomain(dataType: Double.self), along: .horizontal, in: frames, on: proxy)
            vertical = Scale(proxy.yDomain(dataType: Double.self), along: .vertical, in: frames, on: proxy)
        }

        subscript(_ axis: Axis) -> Scale { axis == .horizontal ? horizontal : vertical }

        func matches(_ other: Self, on axes: Axis.Set) -> Bool { (!axes.contains(.horizontal) || horizontal == other.horizontal) && (!axes.contains(.vertical) || vertical == other.vertical) }

        func confined(_ start: SIMD2<Double>, moving travel: SIMD2<Double>) -> SIMD2<Double> {
            let (x, y) = (horizontal.interval, vertical.interval)
            let origin = SIMD2<Double>(frames.plot.minX, frames.plot.minY)
            let low = origin + SIMD2<Double>(x.lowerBound, y.lowerBound)
            let high = origin + SIMD2<Double>(x.upperBound, y.upperBound)
            let next = (start + travel).clamped(lowerBound: low, upperBound: high)
            return start.replacing(with: next, where: travel .!= SIMD2<Double>.zero)
        }
    }

    struct Targets: Equatable {
        let owner: Namespace.ID
        let path: Path
        let isEditing: Bool
        let isFocused: Bool
    }

    var targets: Targets?
    var limits = AxisLimits()
    private var lease: (owner: UUID, bounds: Bounds?)?

    @ObservationIgnored private var measured: (mapping: Mapping, bounds: Bounds, reveal: @MainActor (Double) -> Void)?

    var held: Bounds? { lease?.bounds }
    var isEditing: Bool { lease != nil || targets?.isEditing == true }

    func measure(_ mapping: Mapping?, bounds: Bounds, reveal: @escaping @MainActor (Double) -> Void) { measured = mapping.map { ($0, bounds, reveal) } }

    func reveal(_ position: Double?) {
        switch (measured, lease, position) {
        case (let plot?, nil, let x?) where x.isFinite: plot.reveal(x)
        default: ()
        }
    }

    func begin(_ mapping: Mapping, for id: UUID, on axes: Axis.Set = [.horizontal, .vertical]) -> Bool {
        let admitted = !isEditing && measured?.mapping.matches(mapping, on: axes) != false
        lease = admitted ? (id, measured?.bounds) : lease
        return admitted
    }

    func end(_ id: UUID) { lease = lease?.owner == id ? nil : lease }
}

private struct ChartEditor<Value: Equatable>: ViewModifier {
    @Edited var value: Value
    let handle: @MainActor (EditSession<Value>) -> ChartHandle<Int>
    let onClick: @MainActor (EventModifiers, Int) -> Void

    func body(content: Content) -> some View { content.chartHandles([handle($value)], onClick: { _, modifiers, count in onClick(modifiers, count) }) }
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

    @MainActor public func chartHandles<ID: Hashable & Sendable>(
        _ handles: some Sequence<ChartHandle<ID>>, selection: Binding<ID?>? = nil, hovered: Binding<ID?>? = nil, active: Binding<ID?>? = nil, onEdit: (@MainActor (ID) -> Void)? = nil,
        onClick: @escaping @MainActor (ID, EventModifiers, Int) -> Void = { _, _, _ in }
    ) -> some View { modifier(ChartHandles(handles: Array(handles), selection: selection, hovered: hovered, active: active, onEdit: onEdit, onClick: onClick)) }

    @MainActor public func chartHandles<Handle: Identifiable>(
        _ handles: some Sequence<Handle>, selection: Binding<Handle.ID?>? = nil, hovered: Binding<Handle.ID?>? = nil,
        editing: @MainActor (Handle) -> (point: EditSession<SIMD2<Double>>, x: AdjustableAxis, y: AdjustableAxis), reset: @MainActor (Handle) -> Text? = { _ in nil },
        onClick: @escaping @MainActor (Handle.ID, EventModifiers, Int) -> Void = { _, _, _ in }
    ) -> some View where Handle.ID: Sendable {
        let grips = handles.map { handle in
            let pair = editing(handle)
            return ChartHandle(id: handle.id, point: pair.point, x: pair.x, y: pair.y, reset: reset(handle))
        }
        return chartHandles(grips, selection: selection, hovered: hovered, onClick: onClick)
    }
}
