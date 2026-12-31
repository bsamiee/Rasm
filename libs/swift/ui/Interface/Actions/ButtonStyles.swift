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
        public var stopSymbol: String = "xmark"
        public var isCircular: Bool = true
    }

    public static let standard = Self()
    public static let icon = Self(prominence: .subtle, failureSymbol: nil)

    public var prominence: ControlProminence = .standard
    public var surface: SurfaceStyle.Tier? = nil
    public var feedback: ControlFeedback = ControlFeedback()
    public var indicator: Indicator? = Indicator()
    public var failureSymbol: String? = "exclamationmark.triangle"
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
        let layout = isSquare ? AnyLayout(SquareControlLayout()) : AnyLayout(ZStackLayout())
        let label = layout { configuration.label }.font(metrics.font).foregroundStyle(colors.foreground(colors[appearance.foreground])).padding(
            .horizontal, isSquare ? metrics.padding.height : metrics.padding.width
        ).padding(.vertical, metrics.padding.height).frame(minWidth: target, maxWidth: sizing == .flexible && !isSquare ? .infinity : nil, minHeight: target)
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
            default: presentation.prominence
            }
        let resting: SurfaceStyle.Tier? =
            switch (explicitTier ?? presentation.surface, isEnabled, prominence) {
            case (let explicit?, _, _): explicit
            case (nil, _, .subtle): showsBorders ? .control(isInteractive: isEnabled) : nil
            case (nil, false, _): .control(isInteractive: false)
            case (nil, true, .destructive): .accent(colors.destructive)
            case (nil, true, .prominent): appearsActive ? .accent() : .control()
            case (nil, true, .standard): .control()
            }
        let wash: SurfaceStyle.Tier? =
            switch (resting, isEnabled, configuration.isPressed, isHovered) {
            case (nil, true, true, _), (.wash?, true, true, _): presentation.feedback.pressed
            case (nil, true, false, true), (.wash?, true, false, true): presentation.feedback.hovered
            default: nil
            }
        let foreground: SolvedColorScheme.Role =
            switch (isEnabled, actionExecution, prominence) {
            case (false, _, _): .disabled
            case (true, .failed, _): .destructive
            case (true, _, .subtle): .secondary
            case (true, _, _): appearsActive ? .primary : .secondary
            }
        return (resting, wash, foreground)
    }
}

extension SurfaceButtonStyle where Outline == ConcentricRectangle {
    public init(tier: SurfaceStyle.Tier? = nil) {
        explicitTier = tier
        outline = nil
    }
}

struct ActionIconLabel: View {
    let systemImage: String
    let title: Text

    @Environment(\.buttonMetrics.minimumDimension) private var target

    var body: some View {
        Label {
            title
        } icon: {
            SystemSymbol(systemImage).resolved.image.accessibilityHidden(true)
        }.labelStyle(.iconOnly).accessibilityLabel(title).frame(minWidth: target, minHeight: target).contentShape(.interaction, Rectangle())
    }
}

struct IconButton: View {
    private let title: Text
    private let systemImage: String
    private let role: ButtonRole?
    private let action: () -> Void

    init(_ title: Text, systemImage: String, role: ButtonRole? = nil, action: @escaping () -> Void) { (self.title, self.systemImage, self.role, self.action) = (title, systemImage, role, action) }
    init(_ title: LocalizedStringResource, systemImage: String, role: ButtonRole? = nil, action: @escaping () -> Void) { self.init(Text(title), systemImage: systemImage, role: role, action: action) }

    var body: some View { Button(role: role, action: action) { ActionIconLabel(systemImage: systemImage, title: title) }.buttonStyle(.plain).help(title) }
}

private struct SquareControlLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let finiteProposal = ProposedViewSize(width: proposal.width.flatMap { width in width.isFinite ? width : nil }, height: proposal.height.flatMap { height in height.isFinite ? height : nil })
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
    @Entry public var actionPresentation: ActionPresentation = .standard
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
            case .regular, _: (spacing.md, spacing.xs + spacing.xxs, typography.body)
            }
        let height = Typography.lineHeight(of: font, in: fontResolutionContext).rounded(toPixel: pixelLength)
        return ButtonMetrics(font: font, padding: CGSize(width: horizontal, height: vertical), minimumDimension: max(spacing.xl, height + 2 * vertical))
    }
}

extension View { public func actionPresentation(_ presentation: ActionPresentation) -> some View { environment(\.actionPresentation, presentation) } }

extension ButtonStyle where Self == SurfaceButtonStyle<ConcentricRectangle> {
    public static var surface: Self { Self() }

    public static func surface(_ tier: SurfaceStyle.Tier) -> Self { Self(tier: tier) }
}

extension ButtonStyle {
    public static func surface<Outline: Shape>(_ tier: SurfaceStyle.Tier? = nil, in outline: Outline) -> Self where Self == SurfaceButtonStyle<Outline> { Self(tier: tier, in: outline) }
}
