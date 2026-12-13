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

    func physical(in direction: LayoutDirection) -> Self {
        switch (direction, self) {
        case (.rightToLeft, .leading): .trailing
        case (.rightToLeft, .trailing): .leading
        default: self
        }
    }

    var isHorizontal: Bool { self == .leading || self == .trailing }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct GraphPort<ID: Hashable & Sendable>: Equatable, Identifiable, Sendable {
    public let id: ID
    public let edge: Edge
    public let direction: GraphPortDirection
    public let title: LocalizedStringResource?
    public let isConnected: Bool

    public init(id: ID, edge: Edge, direction: GraphPortDirection = .bidirectional, title: LocalizedStringResource? = nil, isConnected: Bool = false) {
        self.id = id
        self.edge = edge
        self.direction = direction
        self.title = title
        self.isConnected = isConnected
    }

    public func connection(to other: Self) -> (source: ID, destination: ID)? {
        switch (id != other.id, direction, other.direction) {
        case (true, .output, .input), (true, .output, .bidirectional), (true, .bidirectional, .input), (true, .bidirectional, .bidirectional): (id, other.id)
        case (true, .input, .output), (true, .input, .bidirectional), (true, .bidirectional, .output): (other.id, id)
        default: nil
        }
    }
}

public struct GraphPortPlacement: Equatable, Sendable {
    public let center: CGPoint
    public let edge: Edge
}

private struct GraphPortAnchorKey<ID: Hashable>: PreferenceKey, Sendable {
    enum Entry {
        case location(Anchor<CGPoint>, Edge)
        case duplicate
    }

    static var defaultValue: [ID: Entry] { [:] }

    static func reduce(value: inout [ID: Entry], nextValue: () -> [ID: Entry]) { value.merge(nextValue(), uniquingKeysWith: { _, _ in .duplicate }) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GraphPortView<ID: Hashable & Sendable>: View {
    @Environment(\.graphStyle) private var graphStyle
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @State private var isHovered = false
    @State private var isDragging = false

    private let port: GraphPort<ID>
    private let requestedDiameter: CGFloat?
    private let isHighlighted: Bool
    private let onDrag: (@MainActor (Drag.Transition) -> Void)?
    private let pendingConnection: Binding<GraphPort<ID>?>?
    private let onConnect: (@MainActor (ID, ID) -> Void)?
    private let onAction: (() -> Void)?

    public init(
        _ port: GraphPort<ID>, diameter: CGFloat? = nil, isHighlighted: Bool = false, onDrag: (@MainActor (Drag.Transition) -> Void)? = nil, pendingConnection: Binding<GraphPort<ID>?>? = nil,
        onConnect: (@MainActor (_ source: ID, _ destination: ID) -> Void)? = nil, onAction: (() -> Void)? = nil
    ) {
        self.port = port
        requestedDiameter = diameter
        self.isHighlighted = isHighlighted
        self.onDrag = onDrag
        self.pendingConnection = pendingConnection
        self.onConnect = onConnect
        self.onAction = onAction
    }

    public var body: some View {
        let portStyle = graphStyle.port
        let diameter = requestedDiameter.flatMap { value in value.isFinite ? max(portStyle.minimumDiameter, value) : nil } ?? portStyle.diameter
        let selected = pendingConnection?.wrappedValue?.id == port.id
        let linkable = pendingConnection != nil && onConnect != nil
        let active = selected || port.isConnected || isHighlighted || isHovered || isDragging
        let fillColor = active ? theme.colors.accent : theme.colors.surface
        let borderColor = active ? theme.colors.accent : theme.colors.border
        let pointerStyle: PointerStyle? =
            switch (isEnabled && !suppressesPointerHover, onDrag != nil, isDragging, linkable || onAction != nil) {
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
            Drag.Configuration(minimumDistance: portStyle.dragMinimumDistance), isEnabled: isEnabled && onDrag != nil,
            onTransition: { transition in
                isDragging = transition.phase == .active
                onDrag?(transition)
            }
        ).pointerStyle(pointerStyle).anchorPreference(key: GraphPortAnchorKey<ID>.self, value: .center) { anchor in [port.id: .location(anchor, port.edge.physical(in: layoutDirection))] }
            .accessibilityElement(children: .ignore).accessibilityLabel(port.title.map(Text.init) ?? Text("Port", bundle: .module)).accessibilityValue(Text(port.direction.label))
            .accessibilityAddTraits(port.isConnected || selected ? .isSelected : [])

        switch (pendingConnection, onConnect, onAction) {
        case (let pending?, let connect?, _):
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
        case (_, _, let action?): Button(action: action) { glyph }.buttonStyle(.plain)
        default: glyph
        }
    }
}

extension View {
    public func graphConnections<ID: Hashable, Connections: View>(for _: ID.Type, @ContentBuilder connections: @escaping ([ID: GraphPortPlacement]) -> Connections) -> some View {
        backgroundPreferenceValue(GraphPortAnchorKey<ID>.self) { ports in
            GeometryReader { space in
                connections(
                    ports.compactMapValues { entry in
                        switch entry {
                        case .location(let anchor, let edge): GraphPortPlacement(center: space[anchor], edge: edge)
                        case .duplicate: nil
                        }
                    })
            }
        }
    }
}
