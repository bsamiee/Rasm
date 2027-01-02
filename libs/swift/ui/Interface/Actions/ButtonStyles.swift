public import Accessibility
internal import CasePathsCore
public import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ControlProminence: Hashable, CaseIterable, Sendable {
    case standard
    case prominent
    case subtle
    case destructive
}

@MemberwiseInit(.public) public struct ControlFeedback: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Shake: Hashable, Sendable {
        public var amplitude: CGFloat = 6
        public var cycles: Int = 3
        public var duration: TimeInterval = 0.32
    }

    public var hovered: SurfaceStyle.Tier? = .wash(.hover)
    public var pressed: SurfaceStyle.Tier? = .wash(.pressed)
    public var release: Motion.Timing = .micro
    public var failure: Shake? = Shake()
}

@MemberwiseInit(.public) public struct ActionPresentation: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Indicator: Hashable, Sendable {
        public enum Placement: Hashable, Sendable {
            case beside(HorizontalEdge)
            case inPlaceOfLabel(keepsWidth: Bool = true)
        }

        public var placement: Placement = .inPlaceOfLabel()
        public var controlSize: ControlSize = .mini
        public var delay: Duration = .milliseconds(200)
        public var minimumDuration: Duration = .milliseconds(300)
        public var stopSymbol: SystemSymbol? = nil
        public var isCircular: Bool = true
    }

    public static let icon = Self(prominence: .subtle, failureSymbol: nil)

    public var prominence: ControlProminence = .standard
    public var surface: SurfaceStyle.Tier? = nil
    public var feedback: ControlFeedback = ControlFeedback()
    public var indicator: Indicator? = Indicator()
    public var failureSymbol: SystemSymbol? = SystemSymbol("exclamationmark.triangle")
    public var failureAnnouncementPriority: AttributeScopes.AccessibilityAttributes.AnnouncementPriorityAttribute.Value? = .high
}

@MemberwiseInit(.public) public struct ButtonMetrics: Equatable, Sendable {
    public let font: Font
    public let padding: CGSize
    public let minimumDimension: CGFloat
}

public struct SurfaceButtonStyle<Outline: Shape>: ButtonStyle {
    private let explicitTier: SurfaceStyle.Tier?
    private let outline: Outline?

    @Environment(\.theme.colors) private var colors
    @Environment(\.configuredTheme.controls.pressScaleFactor) private var pressScale
    @Environment(\.buttonOutline) private var defaultOutline
    @Environment(\.actionExecution) private var actionExecution
    @Environment(\.actionPresentation) private var presentation
    @Environment(\.buttonMetrics) private var metrics
    @Environment(\.buttonSizing) private var sizing
    @Environment(\.accessibilityShowBorders) private var showsBorders
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.keyboardShortcut) private var shortcut
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.motionPolicy) private var motionPolicy

    @State private var isHovered = false

    public init(tier: SurfaceStyle.Tier? = nil, in outline: Outline) {
        explicitTier = tier
        self.outline = outline
    }

    @ContentBuilder public func makeBody(configuration: Configuration) -> some View {
        switch outline {
        case let outline?: button(configuration, in: outline)
        case nil: button(configuration, in: defaultOutline)
        }
    }

    private func button(_ configuration: Configuration, in outline: some Shape) -> some View {
        let fitted = outline.sizeThatFits(ProposedViewSize(width: .infinity, height: metrics.minimumDimension))
        let isSquare = fitted.width == fitted.height
        let appearance = self.appearance(for: configuration)
        let target = metrics.minimumDimension
        let isPressed = isEnabled && configuration.isPressed
        let (layout, inset, width): (AnyLayout, CGFloat, CGFloat?) =
            isSquare ? (AnyLayout(SquareControlLayout()), metrics.padding.height, nil) : (AnyLayout(ZStackLayout()), metrics.padding.width, sizing == .flexible ? .infinity : nil)
        let label = layout { configuration.label }.font(metrics.font).foregroundStyle(colors.foreground(colors[appearance.foreground])).padding(.horizontal, inset).padding(
            .vertical, metrics.padding.height
        ).frame(minWidth: target, maxWidth: width, minHeight: target)
        return Group {
            switch appearance.resting {
            case nil, .some(.wash):
                label.background { (appearance.wash ?? appearance.resting).map { tier in SwiftUI.Color.clear.surface(tier, in: outline).allowsHitTesting(false).accessibilityHidden(true) } }
            case let tier?: label.surface(tier, in: outline)
            }
        }.environment(\.actionHover, isHovered).contentShape([.interaction, .focusEffect], outline).surfaceInteractionScope(in: outline, phase: isPressed ? .pressed : .idle, followsPress: false) {
            hovered in isHovered = hovered
        }.focusEffectDisabled().focusVisibleRing(isFocused: isFocused, in: outline).scaleEffect(isPressed && motionPolicy.permitsMotion ? pressScale : 1.0).motionAnimation(
            configuration.isPressed ? .instant : presentation.feedback.release, value: configuration.isPressed)
    }

    private func appearance(for configuration: Configuration) -> (resting: SurfaceStyle.Tier?, wash: SurfaceStyle.Tier?, foreground: SolvedColorScheme.Role) {
        let prominence: ControlProminence =
            switch (configuration.role, presentation.prominence) {
            case (.some(.destructive), _): .destructive
            case (.some(.confirm), .standard): .prominent
            case (_, .standard) where shortcut == .defaultAction: .prominent
            case (_, let stated): stated
            }
        let active: SolvedColorScheme.Role = appearsActive ? .primary : .secondary
        let (resting, ink): (SurfaceStyle.Tier?, SolvedColorScheme.Role) =
            switch (isEnabled, prominence) {
            case (let isInteractive, .subtle): (showsBorders ? .control(isInteractive: isInteractive) : nil, .secondary)
            case (false, _): (.control(isInteractive: false), active)
            case (true, .destructive): (.accent(colors.destructive), active)
            case (true, .prominent): (appearsActive ? .accent() : .control(), active)
            case (true, .standard): (.control(), active)
            }
        let wash = configuration.isPressed ? presentation.feedback.pressed : isHovered ? presentation.feedback.hovered : nil
        return (explicitTier ?? presentation.surface ?? resting, isEnabled ? wash : nil, !isEnabled ? .disabled : actionExecution.is(\.failed) ? .destructive : ink)
    }
}

extension SurfaceButtonStyle where Outline == ConcentricRectangle {
    public init(tier: SurfaceStyle.Tier? = nil) {
        explicitTier = tier
        outline = nil
    }
}

public struct AccessoryMenuStyle<Face: PrimitiveButtonStyle, Title: LabelStyle>: MenuStyle {
    let face: Face
    let title: Title
    let indicator: Visibility
    let order: MenuOrder
    let fitting: Axis.Set

    public func makeBody(configuration: Configuration) -> some View {
        Menu(configuration).menuStyle(.button).buttonStyle(face).labelStyle(title).menuIndicator(indicator).menuOrder(order).fixedSize(
            horizontal: fitting.contains(.horizontal), vertical: fitting.contains(.vertical))
    }
}

@MemberwiseInit(optionalsDefaultNil: true) struct IconButton: View {
    @Init(label: "_") let title: Text
    let icon: SymbolSource
    let role: ButtonRole?
    let action: @MainActor () -> Void
    @Init(.ignore) @Environment(\.buttonMetrics.minimumDimension) private var target

    var body: some View {
        Button(role: role, action: action) { title.labeled(with: icon).labelStyle(.iconOnly).accessibilityLabel(title).frame(minWidth: target, minHeight: target).contentShape(.interaction, .rect) }
            .buttonStyle(.plain).help(title)
    }
}

private struct InheritedValue: ViewModifier {
    let isInherited: Bool
    let showsIndicator: Bool
    let resetTitle: Text
    let reset: (() -> Void)?

    @Environment(\.theme) private var theme

    func body(content: Content) -> some View {
        let marker = theme.spacing.xs
        content.opacity(isInherited ? theme.controls.disabledOpacity : 1).overlay(alignment: .leading) {
            showsIndicator ? Circle().fill(.theme(.accent)).frame(width: marker, height: marker).padding(.leading, marker).accessibilityHidden(true) : nil
        }.contextMenu { reset.map { Button(action: $0) { resetTitle } } }.accessibilityActions { reset.map { Button(action: $0) { resetTitle } } }.highPriorityGesture(
            TapGesture().modifiers(theme.adjustment.reset).onEnded { reset?() }, isEnabled: reset != nil)
    }
}

private struct SquareControlLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let finiteProposal = ProposedViewSize(width: proposal.width?.nonnegativeFinite, height: proposal.height?.nonnegativeFinite)
        let side =
            subviews.map { subview in
                let size = subview.sizeThatFits(finiteProposal)
                return max(size.width, size.height)
            }.max() ?? 0
        return CGSize(width: side, height: side)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        subviews.forEach { subview in subview.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(bounds.size)) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var actionPresentation = ActionPresentation()
    @Entry var actionHover: Bool?
    @Entry private var explicitButtonMetrics: ButtonMetrics?
    fileprivate var buttonOutline: ConcentricRectangle { configuredTheme.surfaceShape(.control) }

    public var buttonMetrics: ButtonMetrics {
        get { explicitButtonMetrics ?? fittedButtonMetrics }
        set { explicitButtonMetrics = newValue }
    }

    private var fittedButtonMetrics: ButtonMetrics {
        let spacing = configuredTheme.spacing
        let typography = configuredTheme.typography
        let (horizontal, vertical, font): (CGFloat, CGFloat, Font) =
            switch controlSize {
            case .mini: (spacing.xs + spacing.xxs, spacing.xxs, typography.caption)
            case .small: (spacing.sm, spacing.xs, typography.subheadline)
            case .large: (spacing.lg, spacing.sm, typography.headline)
            case .extraLarge: (spacing.lg + spacing.xs, spacing.sm + spacing.xxs, typography.title3)
            case .regular: (spacing.md, spacing.xs + spacing.xxs, typography.body)
            @unknown default: (spacing.md, spacing.xs + spacing.xxs, typography.body)
            }
        let height = Typography.lineHeight(of: font, in: fontResolutionContext).rounded(toPixel: pixelLength)
        return ButtonMetrics(font: font, padding: CGSize(width: horizontal, height: vertical), minimumDimension: max(spacing.xl, height + 2 * vertical))
    }
}

extension View {
    public func actionPresentation(_ presentation: ActionPresentation) -> some View { environment(\.actionPresentation, presentation) }

    public func inheritedValue(_ isInherited: Bool, showsIndicator: Bool? = nil, resetTitle: Text, reset: (() -> Void)?) -> some View {
        modifier(InheritedValue(isInherited: isInherited, showsIndicator: showsIndicator ?? (reset != nil), resetTitle: resetTitle, reset: reset))
    }
}

extension MenuStyle {
    public static func accessory(indicator: Visibility = .hidden, order: MenuOrder = .automatic, fitting: Axis.Set = [.horizontal, .vertical]) -> Self
    where Self == AccessoryMenuStyle<BorderlessButtonStyle, IconOnlyLabelStyle> { accessory(face: .borderless, title: .iconOnly, indicator: indicator, order: order, fitting: fitting) }

    public static func accessory<Title: LabelStyle>(title: Title, indicator: Visibility = .hidden, order: MenuOrder = .automatic, fitting: Axis.Set = [.horizontal, .vertical]) -> Self
    where Self == AccessoryMenuStyle<BorderlessButtonStyle, Title> { accessory(face: .borderless, title: title, indicator: indicator, order: order, fitting: fitting) }

    public static func accessory<Face: PrimitiveButtonStyle>(face: Face, indicator: Visibility = .hidden, order: MenuOrder = .automatic, fitting: Axis.Set = [.horizontal, .vertical]) -> Self
    where Self == AccessoryMenuStyle<Face, IconOnlyLabelStyle> { accessory(face: face, title: .iconOnly, indicator: indicator, order: order, fitting: fitting) }

    public static func accessory<Face: PrimitiveButtonStyle, Title: LabelStyle>(
        face: Face, title: Title, indicator: Visibility = .hidden, order: MenuOrder = .automatic, fitting: Axis.Set = [.horizontal, .vertical]
    ) -> Self where Self == AccessoryMenuStyle<Face, Title> { Self(face: face, title: title, indicator: indicator, order: order, fitting: fitting) }
}

extension ButtonStyle where Self == SurfaceButtonStyle<ConcentricRectangle> {
    public static var surface: Self { Self() }

    public static func surface(_ tier: SurfaceStyle.Tier) -> Self { Self(tier: tier) }
}

extension ButtonStyle {
    public static func surface<Outline: Shape>(_ tier: SurfaceStyle.Tier? = nil, in outline: Outline) -> Self where Self == SurfaceButtonStyle<Outline> { Self(tier: tier, in: outline) }
}
