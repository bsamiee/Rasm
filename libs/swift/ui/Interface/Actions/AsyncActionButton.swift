internal import Accessibility
public import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PRESENTATION]

public enum ControlProminence: Hashable, CaseIterable, Sendable {
    case standard
    case prominent
    case subtle
    case destructive
}

public enum ControlShape: Hashable, CaseIterable, Sendable {
    case automatic
    case rounded
    case capsule
    case circle
}

@MemberwiseInit(.public) public struct ControlFeedback: Hashable, Sendable {
    public var hovered: SurfaceStyle.Tier? = .wash(.hover)
    public var pressed: SurfaceStyle.Tier? = .wash(.pressed)
    public var release: Motion.Timing = .micro
}

@MemberwiseInit(.public) public struct ActionPresentation: Equatable, Hashable, Sendable {
    public static let standard = Self()
    public static let icon = Self(prominence: .subtle, shape: .circle)

    public var prominence: ControlProminence = .standard
    public var shape: ControlShape = .automatic
    public var surface: SurfaceStyle.Tier? = nil
    public var feedback: ControlFeedback = ControlFeedback()
    public var preservesWidthWhileLoading: Bool = true
    public var showsProgress: Bool = true
}

@MemberwiseInit(.public) public struct ButtonMetrics: Equatable, Sendable {
    public let font: Font
    public let padding: CGSize
    public let minimumDimension: CGFloat
}

public struct SurfaceButtonStyle: ButtonStyle {
    private let explicitTier: SurfaceStyle.Tier?
    private let explicitShape: ControlShape?

    @Environment(\.theme) private var theme
    @Environment(\.actionExecution) private var actionExecution
    @Environment(\.actionPresentation) private var presentation
    @Environment(\.buttonMetrics) private var metrics
    @Environment(\.accessibilityShowBorders) private var showsBorders
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.keyboardShortcut) private var shortcut
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var isHovered = false

    public init(tier: SurfaceStyle.Tier? = nil, shape: ControlShape? = nil) {
        explicitTier = tier
        explicitShape = shape
    }

    @ContentBuilder public func makeBody(configuration: Configuration) -> some View {
        switch explicitShape ?? presentation.shape {
        case .automatic, .rounded: button(configuration, in: theme.surfaceShape(.control))
        case .capsule: button(configuration, in: Capsule())
        case .circle: button(configuration, in: Circle(), square: true)
        }
    }

    private func button(_ configuration: Configuration, in outline: some Shape, square: Bool = false) -> some View {
        let appearance = self.appearance(for: configuration)
        let target = metrics.minimumDimension
        let isPressed = isEnabled && configuration.isPressed
        let layout = square ? AnyLayout(SquareControlLayout()) : AnyLayout(ZStackLayout())
        let label = layout { configuration.label }.font(metrics.font).foregroundStyle(.theme(appearance.foreground)).padding(.horizontal, square ? metrics.padding.height : metrics.padding.width)
            .padding(.vertical, metrics.padding.height).frame(minWidth: target, minHeight: target)
        return Group {
            switch appearance.resting {
            case nil, .some(.wash):
                label.background { (appearance.wash ?? appearance.resting).map { tier in SwiftUI.Color.clear.surface(tier, in: outline).allowsHitTesting(false).accessibilityHidden(true) } }
            case let tier?: label.surface(tier, in: outline)
            }
        }.contentShape([.interaction, .focusEffect], outline).surfaceInteractionScope(phase: isPressed ? .pressed : .idle, followsPress: false) { isHovered = $0 }.focusEffectDisabled()
            .focusVisibleRing(isFocused: isFocused, in: outline).scaleEffect(isPressed && motionPolicy.permitsMotion ? theme.controls.pressScaleFactor : 1.0).motionAnimation(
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
            case (nil, true, .destructive): .accent(theme.colors.destructive)
            case (nil, true, .prominent): appearsActive ? .accent(theme.colors.accent) : .control()
            case (nil, true, .standard): .control()
            }
        let wash: SurfaceStyle.Tier? =
            switch (resting, isEnabled, configuration.isPressed, isHovered) {
            case (nil, true, true, _): presentation.feedback.pressed
            case (nil, true, false, true): presentation.feedback.hovered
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

// --- [BUTTONS]

public struct AsyncActionButton<Label: View, Failure: Error>: View {
    private let role: ButtonRole?
    private let concurrency: ActionConcurrencyPolicy
    private let given: ActionRun?
    private let cancelsOnDisappear: Bool
    private let action: @MainActor (ProgressManager) async throws(Failure) -> Void
    private let onFailure: (@MainActor (Failure) -> Void)?
    private let label: Label

    @Environment(\.actionPresentation) private var presentation
    @Environment(\.reportActionFailure) private var reportActionFailure
    @Environment(\.configuredTheme.spacing) private var spacing
    @Environment(\.isEnabled) private var isEnabled
    @State private var held = ActionRun()

    public init(
        role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, run: ActionRun? = nil, cancelsOnDisappear: Bool = false, onFailure: (@MainActor (Failure) -> Void)? = nil,
        action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Void, @ContentBuilder label: () -> Label
    ) {
        self.role = role
        self.concurrency = concurrency
        given = run
        self.cancelsOnDisappear = cancelsOnDisappear
        self.action = action
        self.onFailure = onFailure
        self.label = label()
    }

    public init(
        role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, run: ActionRun? = nil, cancelsOnDisappear: Bool = false, onFailure: (@MainActor (Failure) -> Void)? = nil,
        action: @escaping @MainActor () async throws(Failure) -> Void, @ContentBuilder label: () -> Label
    ) {
        self.init(role: role, concurrency: concurrency, run: run, cancelsOnDisappear: cancelsOnDisappear, onFailure: onFailure, action: { _ async throws(Failure) in try await action() }, label: label)
    }

    public var body: some View {
        let run = given ?? held
        let owner = ObjectIdentifier(held)
        let execution = run.execution
        let progress: (running: Bool, fraction: Double?) =
            switch execution {
            case .running(let fraction): (true, fraction)
            case .idle, .succeeded, .failed: (false, nil)
            }
        let showsProgress = progress.running && presentation.showsProgress
        let indicator = ProgressView(value: progress.fraction).progressViewStyle(.circular).controlSize(.mini).accessibilityHidden(true)
        let value: Text? =
            switch (execution, run.statusMessage) {
            case (.idle, _), (.succeeded, _): nil
            case (.running, let message?), (.failed, let message?): Text(verbatim: message)
            case (.running(let fraction?), nil): Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
            case (.running(nil), nil): Text("In progress", bundle: .module)
            case (.failed, nil): nil
            }
        let warns =
            switch (execution, presentation.shape) {
            case (.failed, .automatic), (.failed, .rounded), (.failed, .capsule): true
            case (.failed, .circle), (.idle, _), (.running, _), (.succeeded, _): false
            }
        let title = HStack(spacing: spacing.xs) {
            warns ? Image(systemName: "exclamationmark.triangle").accessibilityHidden(true) : nil
            label
        }
        let start: @MainActor () -> Bool = { [weak run, isEnabled, concurrency, action, onFailure, reportActionFailure] in
            isEnabled
                && run?.start(concurrency, action: action) { outcome in
                    switch outcome {
                    case .some(.success), nil: break
                    case .some(.failure(let failure)):
                        AccessibilityNotification.Announcement(AttributedString(failure.localizedDescription, attributes: AttributeContainer.accessibilitySpeechAnnouncementPriority(.high))).post()
                        (onFailure ?? reportActionFailure)?(failure)
                    }
                } == true
        }
        run.attach(owner, action: start)
        return Button(role: role) {
            _ = start()
        } label: {
            switch (presentation.preservesWidthWhileLoading, showsProgress) {
            case (true, _): title.opacity(showsProgress ? 0 : 1).overlay { showsProgress ? indicator : nil }
            case (false, false): title
            case (false, true): indicator
            }
        }.accessibilityAddTraits(progress.running ? .updatesFrequently : []).accessibilityLabel { existing in
            switch execution {
            case .running where showsProgress: label
            default: existing
            }
        }.accessibilityValue(value ?? Text(verbatim: ""), isEnabled: value != nil).environment(\.actionExecution, execution).environment(\.actionStatusMessage, run.statusMessage).onAppear {
            run.attach(owner, action: start)
        }.onDisappear {
            run.detach(owner)
            (cancelsOnDisappear ? run : nil)?.cancel()
        }.id(ObjectIdentifier(run))
    }
}

extension AsyncActionButton where Label == Text {
    public init(
        _ title: LocalizedStringResource, role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, run: ActionRun? = nil, cancelsOnDisappear: Bool = false,
        onFailure: (@MainActor (Failure) -> Void)? = nil, action: @escaping @MainActor () async throws(Failure) -> Void
    ) { self.init(role: role, concurrency: concurrency, run: run, cancelsOnDisappear: cancelsOnDisappear, onFailure: onFailure, action: action) { Text(title) } }

    public init(
        _ title: LocalizedStringResource, role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, run: ActionRun? = nil, cancelsOnDisappear: Bool = false,
        onFailure: (@MainActor (Failure) -> Void)? = nil, action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Void
    ) { self.init(role: role, concurrency: concurrency, run: run, cancelsOnDisappear: cancelsOnDisappear, onFailure: onFailure, action: action) { Text(title) } }
}

struct CopyFeedbackButton: View {
    let title: Text
    let feedbackDuration: Duration
    let action: @MainActor () -> Bool

    @Environment(\.configuredTheme.typography) private var typography
    @State private var copied: UUID?

    init(_ title: Text, feedbackDuration: Duration = .seconds(2), action: @escaping @MainActor () -> Bool) {
        self.title = title
        self.feedbackDuration = feedbackDuration
        self.action = action
    }

    var body: some View {
        Button {
            copied = action() ? UUID() : nil
        } label: {
            Label {
                title
            } icon: {
                SystemSymbol(copied == nil ? "doc.on.doc" : "checkmark").resolved
            }.labelStyle(.iconOnly).font(typography.caption)
        }.buttonStyle(.surface).actionPresentation(.icon).help(title).accessibilityValue(Text("Copied", bundle: .module), isEnabled: copied != nil).task(id: copied) {
            switch copied {
            case let token?:
                switch await Result(catching: { try await Task.sleep(for: feedbackDuration) }) {
                case .success where copied == token: copied = nil
                case .success, .failure: break
                }
            case nil: break
            }
        }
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
            SystemSymbol(systemImage).resolved
        }.labelStyle(.iconOnly).frame(minWidth: target, minHeight: target).contentShape(.interaction, Rectangle())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var actionExecution: ExecutionState<any Error> = .idle
    @Entry public var actionStatusMessage: String?
    @Entry public var actionPresentation: ActionPresentation = .standard
    @Entry var reportActionFailure: (@MainActor (any Error) -> Void)?

    public var buttonMetrics: ButtonMetrics {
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

extension View {
    public func actionPresentation(_ presentation: ActionPresentation) -> some View { environment(\.actionPresentation, presentation) }

    public func onActionFailure(perform report: @escaping @MainActor (any Error) -> Void) -> some View { environment(\.reportActionFailure, report) }
}

extension ButtonStyle where Self == SurfaceButtonStyle {
    public static var surface: Self { Self() }

    public static func surface(_ tier: SurfaceStyle.Tier, shape: ControlShape = .automatic) -> Self { Self(tier: tier, shape: shape) }
}
