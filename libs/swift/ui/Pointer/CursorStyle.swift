public import AppKit
public import DeveloperToolsSupport
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct CursorImage: Equatable, Sendable {
    public enum Source: Equatable, Sendable {
        case image(Image)
        case resource(ImageResource)
    }

    public let source: Source
    public let hotSpot: UnitPoint

    public init(image: Image, hotSpot: UnitPoint = .center) {
        source = .image(image)
        self.hotSpot = hotSpot
    }

    public init(resource: ImageResource, hotSpot: UnitPoint = .center) {
        source = .resource(resource)
        self.hotSpot = hotSpot
    }

    public var swiftUIStyle: PointerStyle {
        switch source {
            case .image(let image): .image(image, hotSpot: hotSpot)
            case .resource(let resource): .image(resource, hotSpot: hotSpot)
        }
    }
}

public enum CursorStyle: Equatable, Sendable {
    case `default`
    case horizontalText
    case verticalText
    case rectSelection
    case grabIdle
    case grabActive
    case link
    case zoomIn
    case zoomOut
    case columnResize(directions: HorizontalDirection.Set = .all)
    case rowResize(directions: VerticalDirection.Set = .all)
    case frameResize(position: FrameResizePosition, directions: FrameResizeDirection.Set = .all)
    case image(CursorImage)

    public static func image(_ image: Image, hotSpot: UnitPoint = .center) -> Self {
        .image(CursorImage(image: image, hotSpot: hotSpot))
    }

    public static func image(_ resource: ImageResource, hotSpot: UnitPoint = .center) -> Self {
        .image(CursorImage(resource: resource, hotSpot: hotSpot))
    }

    public var swiftUIStyle: PointerStyle {
        switch self {
            case .default: .default
            case .horizontalText: .horizontalText
            case .verticalText: .verticalText
            case .rectSelection: .rectSelection
            case .grabIdle: .grabIdle
            case .grabActive: .grabActive
            case .link: .link
            case .zoomIn: .zoomIn
            case .zoomOut: .zoomOut
            case .columnResize(let directions): .columnResize(directions: directions)
            case .rowResize(let directions): .rowResize(directions: directions)
            case .frameResize(let position, let directions): .frameResize(position: position, directions: directions)
            case .image(let descriptor): descriptor.swiftUIStyle
        }
    }

    @MainActor public var appKitCursor: NSCursor? {
        _ = NSApplication.shared
        return switch self {
            case .default:
                .arrow
            case .horizontalText:
                .iBeam
            case .verticalText:
                .iBeamCursorForVerticalLayout
            case .rectSelection:
                .crosshair
            case .grabIdle:
                .openHand
            case .grabActive:
                .closedHand
            case .link:
                .pointingHand
            case .zoomIn:
                .zoomIn
            case .zoomOut:
                .zoomOut
            case .columnResize(let directions):
                switch directions {
                    case .leading: .columnResize(directions: .left)
                    case .trailing: .columnResize(directions: .right)
                    default: .columnResize
                }
            case .rowResize(let directions):
                switch directions {
                    case .up: .rowResize(directions: .up)
                    case .down: .rowResize(directions: .down)
                    default: .rowResize
                }
            case .frameResize(let position, let directions):
                Self.appKitFrameResizeCursor(position: position, directions: directions)
            case .image:
                nil
        }
    }

    @MainActor
    private static func appKitFrameResizeCursor(
        position: FrameResizePosition,
        directions: FrameResizeDirection.Set,
    ) -> NSCursor {
        let appKitPosition: NSCursor.FrameResizePosition =
            switch position {
                case .top: .top
                case .leading: .left
                case .bottom: .bottom
                case .trailing: .right
                case .topLeading: .topLeft
                case .topTrailing: .topRight
                case .bottomLeading: .bottomLeft
                case .bottomTrailing: .bottomRight
                @unknown default: .top
            }
        let appKitDirections: NSCursor.FrameResizeDirection.Set =
            switch (directions.contains(.inward), directions.contains(.outward)) {
                case (true, true), (false, false): .all
                case (true, false): .inward
                case (false, true): .outward
            }
        return .frameResize(position: appKitPosition, directions: appKitDirections)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var cursorStyle: CursorStyle?
}

extension View {
    public func cursorStyle(_ style: CursorStyle?, overridesEnvironment: Bool = true) -> some View {
        modifier(CursorStyleModifier(style: style, overridesEnvironment: overridesEnvironment))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct CursorStyleModifier: ViewModifier {
    let style: CursorStyle?
    let overridesEnvironment: Bool

    @Environment(\.cursorStyle) private var inheritedStyle
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        let resolved: CursorStyle? =
            switch (isEnabled, overridesEnvironment) {
                case (false, _): nil
                case (true, true): style ?? inheritedStyle
                case (true, false): inheritedStyle ?? style
            }
        content
            .environment(\.cursorStyle, resolved)
            .pointerStyle(resolved?.swiftUIStyle)
    }
}
