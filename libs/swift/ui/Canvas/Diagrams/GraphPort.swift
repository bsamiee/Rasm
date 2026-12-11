internal import Appearance
public import CoreGraphics
internal import Foundation
public import Interaction
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GraphPortDirection: Equatable, Hashable, CaseIterable, Sendable {
    case input
    case output
    case bidirectional
}

public enum GraphPortEdge: Equatable, Hashable, CaseIterable, Sendable {
    case leading
    case trailing
    case top
    case bottom

    public var outwardNormal: CGVector {
        switch self {
            case .leading: CGVector(dx: -1, dy: 0)
            case .trailing: CGVector(dx: 1, dy: 0)
            case .top: CGVector(dx: 0, dy: -1)
            case .bottom: CGVector(dx: 0, dy: 1)
        }
    }

    public var isHorizontal: Bool {
        self == .leading || self == .trailing
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct GraphPort<ID: Hashable & Sendable>: Equatable, Identifiable, Sendable {
    public let id: ID
    public let edge: GraphPortEdge
    public let direction: GraphPortDirection
    public let title: String?
    public let isConnected: Bool

    public init(
        id: ID,
        edge: GraphPortEdge,
        direction: GraphPortDirection = .bidirectional,
        title: String? = nil,
        isConnected: Bool = false,
    ) {
        self.id = id
        self.edge = edge
        self.direction = direction
        self.title = title
        self.isConnected = isConnected
    }
}

public struct GraphPortAnchorKey<ID: Hashable>: PreferenceKey, Sendable {
    public static var defaultValue: [ID: Anchor<CGPoint>] { [:] }

    public static func reduce(value: inout [ID: Anchor<CGPoint>], nextValue: () -> [ID: Anchor<CGPoint>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GraphPortView<ID: Hashable & Sendable>: View {
    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @State private var isDragging = false

    private let port: GraphPort<ID>
    private let diameter: CGFloat
    private let isHighlighted: Bool
    private let onDrag: (@MainActor (Drag.Transition) -> Void)?
    private let onAction: (() -> Void)?

    public init(
        _ port: GraphPort<ID>,
        diameter: CGFloat = 10,
        isHighlighted: Bool = false,
        onDrag: (@MainActor (Drag.Transition) -> Void)? = nil,
        onAction: (() -> Void)? = nil,
    ) {
        self.port = port
        self.diameter = max(6, diameter.isFinite ? diameter : 10)
        self.isHighlighted = isHighlighted
        self.onDrag = onDrag
        self.onAction = onAction
    }

    public var body: some View {
        let active = port.isConnected || isHighlighted || isHovered || isDragging
        let fillColor = active ? theme.colors.accent : theme.colors.surface
        let borderColor = active ? theme.colors.accent : theme.colors.border
        let glyph = Circle()
            .fill(fillColor)
            .frame(width: diameter, height: diameter)
            .hairlineBorder(borderColor, in: Circle(), widthMultiplier: active ? 2 : 1)
            .scaleEffect((isHovered || isDragging) && isEnabled ? 1.2 : 1.0)
            .contentShape(Circle().inset(by: -4))
            .onHoverIntent { admitted in
                isHovered = admitted
            }
            .pointerDrag(
                Drag.Configuration(minimumDistance: 2),
                isEnabled: isEnabled && onDrag != nil,
                onTransition: { transition in
                    isDragging = transition.phase == .active
                    onDrag?(transition)
                },
            )
            .cursorStyle(onDrag != nil ? (isDragging ? .grabActive : .grabIdle) : (onAction != nil ? .link : nil))
            .anchorPreference(key: GraphPortAnchorKey<ID>.self, value: .center) { anchor in
                [port.id: anchor]
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(port.title.map(Text.init(verbatim:)) ?? Text("Port", bundle: .module))
            .accessibilityAddTraits(port.isConnected ? .isSelected : [])

        if let onAction {
            Button(action: onAction) { glyph }
                .buttonStyle(.plain)
        } else {
            glyph
        }
    }
}
