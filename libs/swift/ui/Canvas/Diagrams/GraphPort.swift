internal import Algorithms
public import CoreGraphics
public import Foundation
public import Interface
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

    public func connection(to other: Self) -> (source: ID, destination: ID)? {
        switch (id != other.id, direction.oriented(with: other.direction)) {
        case (true, true?): (id, other.id)
        case (true, false?): (other.id, id)
        default: nil
        }
    }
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

    func matches(_ other: Self, within tolerance: CGFloat) -> Bool {
        edge == other.edge && tangent == other.tangent && abs(center.x - other.center.x) <= tolerance && abs(center.y - other.center.y) <= tolerance
    }

    func lead(_ distance: CGFloat) -> CGPoint { CGPoint(x: center.x + tangent.dx * distance, y: center.y + tangent.dy * distance) }

    func offset(by delta: CGVector) -> Self { Self(center: CGPoint(x: center.x + delta.dx, y: center.y + delta.dy), edge: edge, tangent: tangent) }

    func carried(from old: CGRect, to new: CGRect) -> Self { offset(by: CGVector(dx: new.minX - old.minX, dy: new.minY - old.minY)) }
}

private struct GraphPortAnchorKey<ID: Hashable>: PreferenceKey, Sendable {
    enum Entry {
        case location(Anchor<CGPoint>, Edge, CGVector?)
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

    private var pending: Binding<GraphPort<ID, Kind>?>? { activation?.pending }

    private var isPending: Bool { pending?.wrappedValue?.id == port.id }

    private func activate() {
        switch (activation, pending?.wrappedValue) {
        case (.action(let action)?, _): action()
        case (.connection(let pending, _)?, nil): pending.wrappedValue = port
        case (.connection(let pending, _)?, let first?) where first.id == port.id: pending.wrappedValue = nil
        case (.connection(let pending, let connect)?, let first?):
            switch first.connection(to: port) {
            case let ends?:
                pending.wrappedValue = nil
                connect(ends.source, ends.destination)
            case nil: ()
            }
        case (nil, _): ()
        }
    }

    private func drag(_ transition: Drag.Transition) {
        isDragging = transition.phase == .active
        onDrag?(transition)
    }

    public var body: some View {
        let portStyle = graphStyle.port
        let diameter = portStyle.visibleDiameter(requestedDiameter)
        let active = isPending || isConnected || isHighlighted || isHovered || isDragging
        let color = active ? theme.colors.accent : theme.colors.border
        let glyph = Circle().fill(active ? theme.colors.accent : theme.colors.surface).frame(width: diameter, height: diameter).hairlineBorder(
            color, in: Circle(), widthMultiplier: active ? portStyle.activeBorderWidthMultiplier : portStyle.borderWidthMultiplier
        ).scaleEffect((isHovered || isDragging) && isEnabled ? portStyle.hoverScaleFactor : 1.0).contentShape(Circle().inset(by: -portStyle.hitTargetOutset)).anchorPreference(
            key: GraphPortAnchorKey<ID>.self, value: .center
        ) { anchor in [port.id: .location(anchor, port.edge.physical(in: layoutDirection), port.tangent)] }.accessibilityElement(children: .ignore).accessibilityLabel(
            port.title.map(Text.init) ?? Text("Port", bundle: .module)
        ).accessibilityValue(isConnected ? Text("\(Text(port.direction.label)), connected", bundle: .module) : Text(port.direction.label)).accessibilityAddTraits(isPending ? .isSelected : [])
            .accessibilityActions {
                (isConnected ? onDetach : nil).map { detach in Button(LocalizedStringResource("Detach Connections", bundle: .module), action: detach) }
                pending.flatMap { $0.wrappedValue == nil ? nil : $0 }.map { pending in Button(LocalizedStringResource("Cancel Connection", bundle: .module)) { pending.wrappedValue = nil } }
            }

        target(glyph).onHoverIntent { admitted in isHovered = admitted }.pointerStyle(
            .interactive(isEnabled: isEnabled && !suppressesPointerHover, canActivate: activation != nil, canDrag: onDrag != nil, isDragging: isDragging)
        ).onKeyPress(.escape) {
            let cancelled = pending.flatMap { $0.wrappedValue == nil ? nil : $0 }
            cancelled?.wrappedValue = nil
            return cancelled == nil ? .ignored : .handled
        }.onDeleteCommand(perform: isConnected ? onDetach.map { detach in { detach() } } : nil)
    }

    @ContentBuilder private func target(_ glyph: some View) -> some View {
        switch (activation, onDrag) {
        case (.some, .some): Button(action: activate) { glyph }.buttonStyle(.plain).overlay { contactSurface }
        case (.some, nil): Button(action: activate) { glyph }.buttonStyle(.plain)
        case (nil, _): glyph.pointerDrag(dragConfiguration, coordinateSpace: coordinateSpace, isEnabled: isEnabled && onDrag != nil, onTransition: drag)
        }
    }

    private var dragConfiguration: Drag.Configuration { Drag.Configuration(minimumDistance: graphStyle.port.dragMinimumDistance) }

    private var contactSurface: some View {
        let pressed = Color.clear.contentShape(Circle()).pointerDrag(dragConfiguration, coordinateSpace: coordinateSpace, onClick: { _ in activate() }, onTransition: drag)
        let touched = pressed.onTapGesture(count: 1, coordinateSpace: .local, inputKinds: .directTouch) { _ in activate() }
        return touched.padding(-graphStyle.port.hitTargetOutset).accessibilityHidden(true)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGVector {
    var unit: Self? {
        let length = hypot(dx, dy)
        return length.isFinite && length > 0 ? Self(dx: dx / length, dy: dy / length) : nil
    }
}

extension GraphPortGeometry {
    public static func resolve<ID: Hashable & Sendable, Kind: Hashable & Sendable>(
        ports: [GraphPort<ID, Kind>], in nodeBounds: CGRect, layoutDirection: LayoutDirection = .leftToRight, overrides: [ID: Self] = [:]
    ) -> [ID: Self] {
        let byEdge = Dictionary(grouping: ports.uniqued(on: \.id)) { port in port.edge.physical(in: layoutDirection) }
        let entries: [(ID, Self)] = byEdge.flatMap { physicalEdge, group in
            let anchor = physicalEdge.unitPoint
            return group.enumerated().map { index, port in
                let fraction = port.offsetFraction ?? (CGFloat(index + 1) / CGFloat(group.count + 1))
                let (x, y) = physicalEdge.isHorizontal ? (anchor.x, fraction) : (fraction, anchor.y)
                let declared = CGPoint(x: nodeBounds.minX + nodeBounds.width * x, y: nodeBounds.minY + nodeBounds.height * y)
                let measured = overrides[port.id].map { held in port.tangent.map { Self(center: held.center, edge: held.edge, tangent: $0) } ?? held }
                return (port.id, measured ?? Self(center: declared, edge: physicalEdge, tangent: port.tangent))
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
                        case .location(let anchor, let edge, let tangent): GraphPortGeometry(center: space[anchor], edge: edge, tangent: tangent)
                        case .duplicate: nil
                        }
                    })
            }
        }
    }
}
