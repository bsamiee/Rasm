internal import Algorithms
public import CoreGraphics
public import Foundation
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphPortDirection: Hashable, CaseIterable, Sendable {
    case input
    case output
    case bidirectional

    var label: LocalizedStringResource {
        switch self {
        case .input: .init("Input", bundle: .module)
        case .output: .init("Output", bundle: .module)
        case .bidirectional: .init("Bidirectional", bundle: .module)
        }
    }

    public func oriented(with other: Self) -> Bool? {
        switch (self, other) {
        case (.output, .input), (.output, .bidirectional), (.bidirectional, .input), (.bidirectional, .bidirectional): true
        case (.input, .output), (.input, .bidirectional), (.bidirectional, .output): false
        case (.input, .input), (.output, .output): nil
        }
    }
}

public enum GraphPortCardinality: Hashable, Sendable {
    case single
    case unlimited
    case maximum(Int)

    public func permits(existingCount: Int) -> Bool {
        switch self {
        case .single: existingCount < 1
        case .unlimited: true
        case .maximum(let limit): existingCount < max(0, limit)
        }
    }
}

public struct EmptyPortKind: Hashable, Sendable { public init() {} }

public struct GraphPort<ID: Hashable & Sendable, Kind: Hashable & Sendable>: Equatable, Identifiable, Sendable {
    public let id: ID
    public let edge: Edge
    public let direction: GraphPortDirection
    public let kind: Kind
    public let cardinality: GraphPortCardinality
    public let offsetFraction: CGFloat?
    public let tangent: CGVector?
    public let title: LocalizedStringResource?

    public init(
        id: ID, edge: Edge, kind: Kind = EmptyPortKind(), direction: GraphPortDirection = .bidirectional, cardinality: GraphPortCardinality = .unlimited, offsetFraction: CGFloat? = nil,
        tangent: CGVector? = nil, title: LocalizedStringResource? = nil
    ) {
        self.id = id
        self.edge = edge
        self.direction = direction
        self.kind = kind
        self.cardinality = cardinality
        self.offsetFraction = offsetFraction.flatMap { value in value.isFinite ? value[within: 0...1] : nil }
        self.tangent = tangent?.unit
        self.title = title
    }

    public func connection(to other: Self) -> (source: ID, destination: ID)? { id == other.id ? nil : direction.oriented(with: other.direction).map { $0 ? (id, other.id) : (other.id, id) } }

    static func spaced(_ ports: some Sequence<Self>) -> [(port: Self, fraction: CGFloat)] {
        Dictionary(grouping: ports, by: \.edge).values.flatMap { group in group.enumerated().map { index, port in (port, port.offsetFraction ?? CGFloat(index + 1) / CGFloat(group.count + 1)) } }
    }

    func geometry(in bounds: CGRect, layoutDirection: LayoutDirection, fraction: CGFloat? = nil, measurement: GraphPortGeometry? = nil) -> GraphPortGeometry {
        let side = measurement?.edge ?? edge.physical(in: layoutDirection)
        var position: CGPoint {
            let anchor = side.unitPoint
            let along = fraction ?? offsetFraction ?? (side.isHorizontal ? anchor.y : anchor.x)
            let (x, y) = side.isHorizontal ? (anchor.x, along) : (along, anchor.y)
            return CGPoint(x: bounds.minX + bounds.width * x, y: bounds.minY + bounds.height * y)
        }
        return GraphPortGeometry(center: measurement?.center ?? position, edge: side, unit: tangent ?? measurement?.tangent ?? side.outwardNormal)
    }
}

public struct GraphPortGeometry: Hashable, Sendable {
    public let center: CGPoint
    public let edge: Edge
    public let tangent: CGVector

    public init(center: CGPoint, edge: Edge, tangent: CGVector? = nil) { self.init(center: center, edge: edge, unit: tangent?.unit ?? edge.outwardNormal) }

    fileprivate init(center: CGPoint, edge: Edge, unit: CGVector) {
        self.center = center
        self.edge = edge
        tangent = unit
    }

    func matches(_ other: Self, within tolerance: CGFloat) -> Bool {
        edge == other.edge && tangent == other.tangent && abs(center.x - other.center.x) <= tolerance && abs(center.y - other.center.y) <= tolerance
    }

    func lead(_ distance: CGFloat) -> CGPoint { CGPoint(x: center.x + tangent.dx * distance, y: center.y + tangent.dy * distance) }

    func offset(by delta: CGVector) -> Self { Self(center: CGPoint(x: center.x + delta.dx, y: center.y + delta.dy), edge: edge, unit: tangent) }

    func carried(from old: CGRect, to new: CGRect) -> Self { old.origin == new.origin ? self : offset(by: CGVector(dx: new.minX - old.minX, dy: new.minY - old.minY)) }

    public static func resolve<ID: Hashable & Sendable, Kind: Hashable & Sendable>(
        ports: [GraphPort<ID, Kind>], in nodeBounds: CGRect, layoutDirection: LayoutDirection = .leftToRight, measurement: (ID) -> Self? = { _ in nil }
    ) -> [ID: Self] {
        let entries = GraphPort<ID, Kind>.spaced(ports.uniqued(on: \.id)).map { port, fraction in
            (port.id, port.geometry(in: nodeBounds, layoutDirection: layoutDirection, fraction: fraction, measurement: measurement(port.id)))
        }
        return Dictionary(uniqueKeysWithValues: entries)
    }
}

public enum GraphPortActivation<ID: Hashable & Sendable, Kind: Hashable & Sendable>: Sendable {
    case action(@MainActor () -> Void)
    case connection(pending: Binding<GraphPort<ID, Kind>?>, connect: @MainActor (_ source: ID, _ destination: ID) -> Void)
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct GraphPortView<ID: Hashable & Sendable, Kind: Hashable & Sendable, Space: CoordinateSpaceProtocol>: View {
    @Init(.ignore) @Environment(\.graphStyle.port) private var portStyle
    @Init(.ignore) @Environment(\.canvasStyle.selectionInputKinds) private var selectionInputs
    @Init(.ignore) @Environment(\.theme.colors) private var colors
    @Init(.ignore) @Environment(\.isEnabled) private var isEnabled
    @Init(.ignore) @Environment(\.layoutDirection) private var layoutDirection
    @Init(.ignore) @Environment(\.suppressesPointerHover) private var suppressesPointerHover

    @Init(.ignore) @State private var isHovered = false
    @Init(.ignore) @State private var isDragging = false

    @Init(.public, label: "_") private let port: GraphPort<ID, Kind>
    @Init(.public, default: false) private let isConnected: Bool
    @Init(.public, label: "diameter") private let requestedDiameter: CGFloat?
    @Init(.public, default: false) private let isHighlighted: Bool
    @Init(.public, default: LocalCoordinateSpace.local) private let coordinateSpace: Space
    @Init(.public) private let activation: GraphPortActivation<ID, Kind>?
    @Init(.public) private let onDrag: (@MainActor (Drag.Transition) -> Void)?
    @Init(.public) private let onDetach: (@MainActor () -> Void)?

    private var pending: Binding<GraphPort<ID, Kind>?>? {
        switch activation {
        case .connection(let binding, _)? where binding.wrappedValue != nil: binding
        default: nil
        }
    }

    private var isPending: Bool { pending?.wrappedValue?.id == port.id }

    private var contactSurface: some View {
        Color.clear.contentShape(Circle()).graphDrag(portStyle.drag, in: coordinateSpace, selecting: selectionInputs, activate: { _ in activate() }, move: drag).padding(-portStyle.hitTargetOutset)
            .accessibilityHidden(true)
    }

    public var body: some View {
        let diameter = portStyle.visibleDiameter(requestedDiameter)
        let active = isPending || isConnected || isHighlighted || isHovered || isDragging
        let color = active ? colors.accent : colors.border
        let glyph = Circle().fill(active ? colors.accent : colors.surface).frame(width: diameter, height: diameter).hairlineBorder(
            color, in: Circle(), widthMultiplier: active ? portStyle.activeBorderWidthMultiplier : portStyle.borderWidthMultiplier
        ).scaleEffect((isHovered || isDragging) && isEnabled ? portStyle.hoverScaleFactor : 1.0).contentShape(Circle().inset(by: -portStyle.hitTargetOutset)).anchorPreference(
            key: GraphPortAnchorKey<ID>.self, value: .center
        ) { anchor in [port.id: (anchor, port.edge.physical(in: layoutDirection), port.tangent)] }.accessibilityElement(children: .ignore).accessibilityLabel(
            port.title.map(Text.init) ?? Text("Port", bundle: .module)
        ).accessibilityValue(isConnected ? Text("\(Text(port.direction.label)), connected", bundle: .module) : Text(port.direction.label)).accessibilityAddTraits(isPending ? .isSelected : [])
            .accessibilityActions {
                (isConnected ? onDetach : nil).map { detach in Button(LocalizedStringResource("Detach Connections", bundle: .module), action: detach) }
                pending.map { pending in Button(LocalizedStringResource("Cancel Connection", bundle: .module)) { pending.wrappedValue = nil } }
            }

        target(glyph).onHoverIntent { admitted in isHovered = admitted }.pointerStyle(
            .interactive(isEnabled: isEnabled && !suppressesPointerHover, canActivate: activation != nil, canDrag: onDrag != nil, isDragging: isDragging)
        ).onKeyPress(.escape) {
            let cancelled = pending
            cancelled?.wrappedValue = nil
            return cancelled == nil ? .ignored : .handled
        }.onDeleteCommand(perform: isConnected ? onDetach.map { detach in { detach() } } : nil)
    }

    @ContentBuilder private func target(_ glyph: some View) -> some View {
        switch activation {
        case .some: Button(action: activate) { glyph }.buttonStyle(.plain).overlay { onDrag == nil ? nil : contactSurface }
        case nil: glyph.pointerDrag(portStyle.drag, coordinateSpace: coordinateSpace, isEnabled: isEnabled && onDrag != nil, onTransition: drag)
        }
    }

    private func activate() {
        switch (activation, pending?.wrappedValue) {
        case (.action(let action)?, _): action()
        case (.connection(let pending, _)?, nil): pending.wrappedValue = port
        case (.connection(let pending, _)?, let first?) where first.id == port.id: pending.wrappedValue = nil
        case (.connection(let pending, let connect)?, let first?):
            switch first.connection(to: port) {
            case let pair?:
                pending.wrappedValue = nil
                connect(pair.source, pair.destination)
            case nil: ()
            }
        case (nil, _): ()
        }
    }

    private func drag(_ transition: Drag.Transition) {
        isDragging = transition.phase == .active
        onDrag?(transition)
    }
}

private struct GraphPortAnchorKey<ID: Hashable>: PreferenceKey, Sendable {
    static var defaultValue: [ID: (anchor: Anchor<CGPoint>, edge: Edge, tangent: CGVector?)?] { [:] }

    static func reduce(value: inout Value, nextValue: () -> Value) { value.merge(nextValue(), uniquingKeysWith: { _, _ in nil }) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGVector {
    var unit: Self? {
        let length = hypot(dx, dy)
        return length.isFinite && length > 0 ? Self(dx: dx / length, dy: dy / length) : nil
    }
}

extension View {
    @MainActor func graphDrag(
        _ configuration: Drag.Configuration, in space: some CoordinateSpaceProtocol, selecting inputs: GestureInputKinds, activate: @escaping @MainActor (EventModifiers) -> Void,
        move: @escaping @MainActor (Drag.Transition) -> Void
    ) -> some View {
        let click: (@MainActor (EventModifiers) -> Void)? = inputs.contains(.pointer) ? activate : nil
        return pointerDrag(configuration, coordinateSpace: space, onClick: { click?($0.modifiers) }, onTransition: move).onTapGesture(
            count: 1, coordinateSpace: .local, inputKinds: inputs.subtracting(.pointer)
        ) { _ in activate([]) }
    }

    public func graphConnections<ID: Hashable, Connections: View>(for _: ID.Type, @ContentBuilder connections: @escaping ([ID: GraphPortGeometry]) -> Connections) -> some View {
        backgroundPreferenceValue(GraphPortAnchorKey<ID>.self) { ports in
            GeometryReader { space in connections(ports.compactMapValues { entry in entry.map { GraphPortGeometry(center: space[$0.anchor], edge: $0.edge, tangent: $0.tangent) } }) }
        }
    }
}
