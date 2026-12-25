internal import Algorithms
public import CoreGraphics
public import Foundation
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphPortDirection: Equatable, Hashable, CaseIterable, Sendable {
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

public enum GraphPortCardinality: Equatable, Hashable, Sendable {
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

public struct EmptyPortKind: Equatable, Hashable, Sendable { public init() {} }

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
        id: ID, edge: Edge, kind: Kind, direction: GraphPortDirection = .bidirectional, cardinality: GraphPortCardinality = .unlimited, offsetFraction: CGFloat? = nil, tangent: CGVector? = nil,
        title: LocalizedStringResource? = nil
    ) {
        self.id = id
        self.edge = edge
        self.direction = direction
        self.kind = kind
        self.cardinality = cardinality
        self.offsetFraction = offsetFraction.flatMap { value in value.isFinite ? min(max(0, value), 1) : nil }
        self.tangent = tangent?.unit
        self.title = title
    }

    public func connection(to other: Self) -> (source: ID, destination: ID)? {
        switch (id != other.id, direction.oriented(with: other.direction)) {
        case (true, true?): (id, other.id)
        case (true, false?): (other.id, id)
        default: nil
        }
    }
}

extension GraphPort where Kind == EmptyPortKind {
    public init(
        id: ID, edge: Edge, direction: GraphPortDirection = .bidirectional, cardinality: GraphPortCardinality = .unlimited, offsetFraction: CGFloat? = nil, tangent: CGVector? = nil,
        title: LocalizedStringResource? = nil
    ) { self.init(id: id, edge: edge, kind: EmptyPortKind(), direction: direction, cardinality: cardinality, offsetFraction: offsetFraction, tangent: tangent, title: title) }
}

public struct GraphPortGeometry: Equatable, Hashable, Sendable {
    public let center: CGPoint
    public let edge: Edge
    public let tangent: CGVector

    public init(center: CGPoint, edge: Edge, tangent: CGVector? = nil) {
        self.center = center
        self.edge = edge
        self.tangent = tangent?.unit ?? edge.outwardNormal
    }

    func offset(by delta: CGVector) -> Self { Self(center: CGPoint(x: center.x + delta.dx, y: center.y + delta.dy), edge: edge, tangent: tangent) }
}

private struct GraphPortAnchorKey<ID: Hashable>: PreferenceKey, Sendable {
    enum Entry {
        case location(Anchor<CGPoint>, Edge)
        case duplicate
    }

    static var defaultValue: [ID: Entry] { [:] }

    static func reduce(value: inout [ID: Entry], nextValue: () -> [ID: Entry]) { value.merge(nextValue(), uniquingKeysWith: { _, _ in .duplicate }) }
}

public enum GraphPortActivation<ID: Hashable & Sendable, Kind: Hashable & Sendable>: Sendable {
    case action(@MainActor () -> Void)
    case connection(pending: Binding<GraphPort<ID, Kind>?>, connect: @MainActor (_ source: ID, _ destination: ID) -> Void)

    var pending: Binding<GraphPort<ID, Kind>?>? {
        switch self {
        case .action: nil
        case .connection(let pending, _): pending
        }
    }
}

public struct GraphPortView<ID: Hashable & Sendable, Kind: Hashable & Sendable, Space: CoordinateSpaceProtocol>: View {
    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @State private var isHovered = false
    @State private var isDragging = false

    private let port: GraphPort<ID, Kind>
    private let isConnected: Bool
    private let requestedDiameter: CGFloat?
    private let isHighlighted: Bool
    private let coordinateSpace: Space
    private let onDrag: (@MainActor (Drag.Transition) -> Void)?
    private let activation: GraphPortActivation<ID, Kind>?
    private let onDetach: (@MainActor () -> Void)?

    public init(
        _ port: GraphPort<ID, Kind>, isConnected: Bool = false, diameter: CGFloat? = nil, isHighlighted: Bool = false, coordinateSpace: Space = .local,
        activation: GraphPortActivation<ID, Kind>? = nil, onDrag: (@MainActor (Drag.Transition) -> Void)? = nil, onDetach: (@MainActor () -> Void)? = nil
    ) {
        self.port = port
        self.isConnected = isConnected
        requestedDiameter = diameter
        self.isHighlighted = isHighlighted
        self.coordinateSpace = coordinateSpace
        self.activation = activation
        self.onDrag = onDrag
        self.onDetach = onDetach
    }

    public var body: some View {
        let portStyle = graphStyle.port
        let diameter = max(portStyle.minimumDiameter, requestedDiameter ?? portStyle.diameter)
        let pending = activation?.pending
        let selected = pending?.wrappedValue?.id == port.id
        let active = selected || isConnected || isHighlighted || isHovered || isDragging
        let fillColor = active ? theme.colors.accent : theme.colors.surface
        let borderColor = active ? theme.colors.accent : theme.colors.border
        let pointerStyle: PointerStyle? =
            switch (isEnabled && !suppressesPointerHover, onDrag != nil, isDragging, activation != nil) {
            case (true, true, true, _): .grabActive
            case (true, true, false, _): .grabIdle
            case (true, false, _, true): .link
            default: nil
            }
        let glyph = Circle().fill(fillColor).frame(width: diameter, height: diameter).hairlineBorder(
            borderColor, in: Circle(), widthMultiplier: active ? portStyle.activeBorderWidthMultiplier : portStyle.borderWidthMultiplier
        ).scaleEffect((isHovered || isDragging) && isEnabled ? portStyle.hoverScaleFactor : 1.0).contentShape(Circle().inset(by: -portStyle.hitTargetOutset)).onHoverIntent { admitted in
            isHovered = admitted
        }.pointerDrag(
            Drag.Configuration(minimumDistance: portStyle.dragMinimumDistance, cancelsOnEscape: true), coordinateSpace: coordinateSpace, isEnabled: isEnabled && onDrag != nil,
            onTransition: { transition in
                isDragging = transition.phase == .active
                onDrag?(transition)
            }
        ).pointerStyle(pointerStyle).anchorPreference(key: GraphPortAnchorKey<ID>.self, value: .center) { anchor in [port.id: .location(anchor, port.edge.physical(in: layoutDirection))] }.onKeyPress(
            .escape
        ) {
            switch pending {
            case let pending? where pending.wrappedValue != nil:
                pending.wrappedValue = nil
                return .handled
            default: return .ignored
            }
        }.onDeleteCommand(perform: isConnected ? onDetach.map { detach in { detach() } } : nil).accessibilityElement(children: .ignore).accessibilityLabel(
            port.title.map(Text.init) ?? Text("Port", bundle: .module)
        ).accessibilityValue(isConnected ? Text("\(Text(port.direction.label)), connected", bundle: .module) : Text(port.direction.label)).accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityActions {
                switch (isConnected, onDetach) {
                case (true, let detach?): Button(action: detach) { Text("Detach Connections", bundle: .module) }
                default: EmptyView()
                }
                switch (pending?.wrappedValue != nil, pending) {
                case (true, let pending?):
                    Button {
                        pending.wrappedValue = nil
                    } label: {
                        Text("Cancel Connection", bundle: .module)
                    }
                default: EmptyView()
                }
            }

        switch activation {
        case .connection(let pending, let connect)?:
            Button {
                switch pending.wrappedValue {
                case let first? where first.id == port.id: pending.wrappedValue = nil
                case let first?:
                    switch first.connection(to: port) {
                    case let endpoints?:
                        pending.wrappedValue = nil
                        connect(endpoints.source, endpoints.destination)
                    case nil: break
                    }
                case nil: pending.wrappedValue = port
                }
            } label: {
                glyph
            }.buttonStyle(.plain)
        case .action(let action)?: Button(action: action) { glyph }.buttonStyle(.plain)
        case nil: glyph
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGVector {
    var unit: Self? {
        let length = hypot(dx, dy)
        return length.isFinite && length > 1e-6 ? Self(dx: dx / length, dy: dy / length) : nil
    }
}

extension Edge {
    var outwardNormal: CGVector {
        switch self {
        case .leading: CGVector(dx: -1, dy: 0)
        case .trailing: CGVector(dx: 1, dy: 0)
        case .top: CGVector(dx: 0, dy: -1)
        case .bottom: CGVector(dx: 0, dy: 1)
        }
    }

    var isHorizontal: Bool { self == .leading || self == .trailing }

    func physical(in direction: LayoutDirection) -> Self {
        switch (direction, self) {
        case (.rightToLeft, .leading): .trailing
        case (.rightToLeft, .trailing): .leading
        default: self
        }
    }
}

public enum GraphPortLayout: Sendable {
    public static func resolve<ID: Hashable & Sendable, Kind: Hashable & Sendable>(
        ports: [GraphPort<ID, Kind>], in nodeBounds: CGRect, layoutDirection: LayoutDirection = .leftToRight, overrides: [ID: GraphPortGeometry] = [:]
    ) -> [ID: GraphPortGeometry] {
        let byEdge = Dictionary(grouping: ports.uniqued(on: \.id)) { port in port.edge.physical(in: layoutDirection) }
        let entries: [(ID, GraphPortGeometry)] = byEdge.flatMap { physicalEdge, group in
            let count = group.count
            return group.enumerated().map { index, port in
                switch overrides[port.id] {
                case let measured?: return (port.id, GraphPortGeometry(center: measured.center, edge: measured.edge, tangent: port.tangent))
                case nil:
                    let fraction = port.offsetFraction ?? (CGFloat(index + 1) / CGFloat(count + 1))
                    let point: CGPoint =
                        switch physicalEdge {
                        case .leading: CGPoint(x: nodeBounds.minX, y: nodeBounds.minY + nodeBounds.height * fraction)
                        case .trailing: CGPoint(x: nodeBounds.maxX, y: nodeBounds.minY + nodeBounds.height * fraction)
                        case .top: CGPoint(x: nodeBounds.minX + nodeBounds.width * fraction, y: nodeBounds.minY)
                        case .bottom: CGPoint(x: nodeBounds.minX + nodeBounds.width * fraction, y: nodeBounds.maxY)
                        }
                    return (port.id, GraphPortGeometry(center: point, edge: physicalEdge, tangent: port.tangent))
                }
            }
        }
        return Dictionary(uniqueKeysWithValues: entries)
    }
}

extension View {
    public func graphConnections<ID: Hashable, Connections: View>(for _: ID.Type, @ContentBuilder connections: @escaping ([ID: GraphPortGeometry]) -> Connections) -> some View {
        backgroundPreferenceValue(GraphPortAnchorKey<ID>.self) { ports in
            GeometryReader { space in
                connections(
                    ports.compactMapValues { entry in
                        switch entry {
                        case .location(let anchor, let edge): GraphPortGeometry(center: space[anchor], edge: edge)
                        case .duplicate: nil
                        }
                    })
            }
        }
    }
}
