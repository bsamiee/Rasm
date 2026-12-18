public import ConcurrencyExtras
public import Foundation
internal import Observation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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

public enum ActionConcurrencyPolicy: Hashable, CaseIterable, Sendable {
    case ignoreWhileRunning
    case restartLatest
}

// --- [MODELS] --------------------------------------------------------------------------

public struct ControlFeedback: Hashable, Sendable {
    public var hovered: SurfaceTier?
    public var pressed: SurfaceTier?
    public var release: MotionScale.Token

    public init(hovered: SurfaceTier? = .selection(strength: .hover), pressed: SurfaceTier? = .selection(strength: .pressed), release: MotionScale.Token = .micro) {
        self.hovered = hovered
        self.pressed = pressed
        self.release = release
    }
}

public struct ActionPresentation: Equatable, Hashable, Sendable {
    public static let standard = Self()
    public static let icon = Self(prominence: .subtle, shape: .circle)

    public var prominence: ControlProminence
    public var shape: ControlShape
    public var surface: SurfaceTier?
    public var feedback: ControlFeedback
    public var preservesWidthWhileLoading: Bool
    public var showsProgress: Bool

    public init(
        prominence: ControlProminence = .standard, shape: ControlShape = .automatic, surface: SurfaceTier? = nil, feedback: ControlFeedback = ControlFeedback(),
        preservesWidthWhileLoading: Bool = true, showsProgress: Bool = true
    ) {
        self.prominence = prominence
        self.shape = shape
        self.surface = surface
        self.feedback = feedback
        self.preservesWidthWhileLoading = preservesWidthWhileLoading
        self.showsProgress = showsProgress
    }
}

public struct ButtonMetrics: Equatable, Sendable {
    public let font: Font
    public let padding: CGSize
    public let minimumDimension: CGFloat

    public init(font: Font, padding: CGSize, minimumDimension: CGFloat) {
        self.font = font
        self.padding = padding
        self.minimumDimension = minimumDimension
    }
}

public struct ActionTriggerID: Hashable, Sendable {
    public let id: ConcurrencyExtras.AnyHashableSendable
    public let namespace: Namespace.ID

    public init<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) {
        self.id = ConcurrencyExtras.AnyHashableSendable(id)
        self.namespace = namespace
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable public final class ActionProgress {
    public private(set) var fractionCompleted: Double?
    public private(set) var statusMessage: String?

    public init(fractionCompleted: Double? = nil, statusMessage: String? = nil) { update(fraction: fractionCompleted, message: statusMessage) }

    public func update(fraction: Double?, message: String? = nil) {
        fractionCompleted = fraction.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        statusMessage = message
    }

    public func reset() { update(fraction: nil) }
}

@MainActor public final class ActionTriggerCenter {
    // --- [STATE]

    private var handlers: [ActionTriggerID: (owner: ObjectIdentifier?, action: @MainActor () -> Bool)] = [:]

    public init() {}

    // --- [TRIGGERS]

    public func register(_ key: ActionTriggerID, action: @escaping @MainActor () -> Bool) { register(key, owner: nil, action: action) }

    public func unregister(_ key: ActionTriggerID) { handlers.removeValue(forKey: key) }

    @discardableResult public func trigger(_ key: ActionTriggerID) -> Bool { handlers[key]?.action() ?? false }

    @discardableResult public func trigger<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> Bool { trigger(ActionTriggerID(id, in: namespace)) }

    fileprivate func register(_ key: ActionTriggerID, owner: ObjectIdentifier?, action: @escaping @MainActor () -> Bool) { handlers[key] = (owner, action) }

    fileprivate func unregister(_ key: ActionTriggerID, owner: ObjectIdentifier) {
        switch handlers[key] {
        case .some(let registration) where registration.owner == owner: unregister(key)
        default: break
        }
    }
}

@MainActor @Observable final class AsyncActionRunner<Failure: Error & Sendable> {
    // --- [STATE]

    private enum Phase {
        case idle
        case running(ActionProgress, Task<Void, Never>)
        case succeeded
        case failed(Failure)
    }

    private var phase: Phase = .idle
    @ObservationIgnored var triggerAction: (@MainActor () -> Bool)?

    isolated deinit { cancel() }

    private var task: Task<Void, Never>? {
        switch phase {
        case .running(_, let task): task
        case .idle, .succeeded, .failed: nil
        }
    }

    var presentation: (execution: ExecutionState<any Error>, statusMessage: String?) {
        switch phase {
        case .idle: (.idle, nil)
        case .running(let progress, _): (.running(progress: progress.fractionCompleted), progress.statusMessage)
        case .succeeded: (.succeeded, nil)
        case .failed(let failure): (.failed(failure), nil)
        }
    }

    // --- [EXECUTION]

    func canStart(isEnabled: Bool, policy: ActionConcurrencyPolicy = .ignoreWhileRunning) -> Bool { isEnabled && (task == nil || policy == .restartLatest) }

    @discardableResult func start(
        isEnabled: Bool, policy: ActionConcurrencyPolicy = .ignoreWhileRunning, action: @escaping @MainActor (ActionProgress) async throws(Failure) -> Void,
        onCompletion: @escaping @MainActor (Result<Void, Failure>?) -> Void
    ) -> Bool {
        switch (isEnabled, task, policy) {
        case (false, _, _), (true, .some, .ignoreWhileRunning): return false
        case (true, let previous, _):
            let progress = ActionProgress()
            let next = Task { @MainActor in
                switch phase {
                case .running(let current, _) where current === progress && !Task.isCancelled:
                    let outcome = await Result { () async throws(Failure) in try await action(progress) }
                    settle(outcome, for: progress, onCompletion: onCompletion)
                default: break
                }
            }
            phase = .running(progress, next)
            previous?.cancel()
            return true
        }
    }

    private func settle(_ outcome: Result<Void, Failure>, for progress: ActionProgress, onCompletion: @MainActor (Result<Void, Failure>?) -> Void) {
        switch phase {
        case .running(let current, _) where current === progress:
            let (terminal, completion): (Phase, Result<Void, Failure>?) =
                switch (outcome, Task.isCancelled) {
                case (_, true), (.failure(is CancellationError), false): (.idle, nil)
                case (.success, false): (.succeeded, outcome)
                case (.failure(let failure), false): (.failed(failure), outcome)
                }
            phase = terminal
            onCompletion(completion)
        default: break
        }
    }

    func cancel() {
        switch phase {
        case .running(_, let task):
            phase = .idle
            task.cancel()
        case .idle, .succeeded, .failed: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var actionExecution: ExecutionState<any Error> = .idle
    @Entry public var actionStatusMessage: String?
    @Entry public var actionPresentation: ActionPresentation = .standard
    @Entry public var actionTriggerCenter: ActionTriggerCenter?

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
        let height = VerticalTextMetrics.snappedToPixel(Typography.lineHeight(of: font, in: fontResolutionContext), pixelLength: pixelLength)
        return ButtonMetrics(font: font, padding: CGSize(width: horizontal, height: vertical), minimumDimension: max(spacing.xl, height + 2 * vertical))
    }
}

extension View {
    public func actionPresentation(_ presentation: ActionPresentation) -> some View { environment(\.actionPresentation, presentation) }

    public func actionTriggerCenter(_ center: ActionTriggerCenter) -> some View { environment(\.actionTriggerCenter, center) }
}

extension ButtonStyle where Self == SurfaceButtonStyle {
    public static var surface: Self { Self() }

    public static func surface(_ tier: SurfaceTier, shape: ControlShape = .automatic) -> Self { Self(tier: tier, shape: shape) }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct SurfaceButtonStyle: ButtonStyle {
    // --- [STATE]

    private let explicitTier: SurfaceTier?
    private let explicitShape: ControlShape?

    @Environment(\.theme) private var theme
    @Environment(\.actionExecution) private var actionExecution
    @Environment(\.actionPresentation) private var presentation
    @Environment(\.buttonMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var isHovered = false

    public init(tier: SurfaceTier? = nil, shape: ControlShape? = nil) {
        explicitTier = tier
        explicitShape = shape
    }

    // --- [BODY]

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
        let label = layout { configuration.label }.font(metrics.font).foregroundStyle(appearance.foreground).padding(.horizontal, square ? metrics.padding.height : metrics.padding.width).padding(
            .vertical, metrics.padding.height
        ).frame(minWidth: target, minHeight: target)
        return Group {
            switch appearance.resting {
            case nil, .some(.selection):
                label.background { (appearance.wash ?? appearance.resting).map { tier in SwiftUI.Color.clear.surface(tier, in: outline).allowsHitTesting(false).accessibilityHidden(true) } }
            case let tier?: label.surface(tier, in: outline)
            }
        }.contentShape([.interaction, .focusEffect], outline).surfaceInteractionScope(phase: isPressed ? .pressed : .idle, followsPress: false) { isHovered = $0 }.focusEffectDisabled()
            .focusVisibleRing(isFocused: isFocused, in: outline).scaleEffect(isPressed && motionPolicy.permitsSpatialMotion ? theme.controls.pressScaleFactor : 1.0).motionAnimation(
                configuration.isPressed ? .instant : presentation.feedback.release, value: configuration.isPressed)
    }

    // --- [APPEARANCE]

    private func appearance(for configuration: Configuration) -> (resting: SurfaceTier?, wash: SurfaceTier?, foreground: SwiftUI.Color) {
        let prominence: ControlProminence =
            switch (configuration.role, presentation.prominence) {
            case (.some(.destructive), _): .destructive
            case (.some(.confirm), .standard): .prominent
            default: presentation.prominence
            }
        let resting: SurfaceTier? =
            switch (explicitTier ?? presentation.surface, isEnabled, prominence) {
            case (let explicit?, _, _): explicit
            case (nil, _, .subtle): nil
            case (nil, false, _): .control(interactivity: .passive)
            case (nil, true, .destructive): .accent(theme.colors.destructive)
            case (nil, true, .prominent): .accent(theme.colors.accent)
            case (nil, true, .standard): .control()
            }
        let wash: SurfaceTier? =
            switch (resting, isEnabled, configuration.isPressed, isHovered) {
            case (nil, true, true, _): presentation.feedback.pressed
            case (nil, true, false, true): presentation.feedback.hovered
            default: nil
            }
        let ink =
            switch (isEnabled, actionExecution, prominence) {
            case (false, _, _): theme.colors.disabled
            case (true, .failed, _): theme.colors.destructive
            case (true, _, .subtle): theme.colors.secondary
            case (true, _, _): appearsActive ? theme.colors.primary : theme.colors.secondary
            }
        let foreground =
            switch resting {
            case .some(.accent(let tint)): SwiftUI.Color(theme.colors.foreground(ink, on: tint ?? theme.colors.accent))
            case .some(.opaque(let role)): SwiftUI.Color(theme.colors.foreground(ink, on: theme.colors[role]))
            default: ink.swiftUIColor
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

public struct AsyncActionButton<Label: View, Failure: Error & Sendable>: View {
    // --- [STATE]

    private struct TriggerRegistration: Equatable {
        let id: ActionTriggerID?
        let center: ActionTriggerCenter?
        let isEnabled: Bool

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.center === rhs.center && lhs.isEnabled == rhs.isEnabled }
    }

    private let role: ButtonRole?
    private let concurrency: ActionConcurrencyPolicy
    private let triggerID: ActionTriggerID?
    private let cancelsOnDisappear: Bool
    private let action: @MainActor (ActionProgress) async throws(Failure) -> Void
    private let onFailure: (@MainActor (Failure) -> Void)?
    private let label: Label

    @Environment(\.actionTriggerCenter) private var triggerCenter
    @Environment(\.actionPresentation) private var presentation
    @Environment(\.isEnabled) private var isEnabled
    @State private var runner = AsyncActionRunner<Failure>()

    public init(
        role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, triggerID: ActionTriggerID? = nil, cancelsOnDisappear: Bool = false,
        onFailure: (@MainActor (Failure) -> Void)? = nil, action: @escaping @MainActor (ActionProgress) async throws(Failure) -> Void, @ContentBuilder label: () -> Label
    ) {
        self.role = role
        self.concurrency = concurrency
        self.triggerID = triggerID
        self.cancelsOnDisappear = cancelsOnDisappear
        self.action = action
        self.onFailure = onFailure
        self.label = label()
    }

    public init(
        role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, triggerID: ActionTriggerID? = nil, cancelsOnDisappear: Bool = false,
        onFailure: (@MainActor (Failure) -> Void)? = nil, action: @escaping @MainActor () async throws(Failure) -> Void, @ContentBuilder label: () -> Label
    ) {
        self.init(
            role: role, concurrency: concurrency, triggerID: triggerID, cancelsOnDisappear: cancelsOnDisappear, onFailure: onFailure, action: { _ async throws(Failure) in try await action() },
            label: label)
    }

    // --- [BODY]

    public var body: some View {
        let state = runner.presentation
        let registration = TriggerRegistration(id: triggerID, center: triggerCenter, isEnabled: isEnabled)
        let owner = ObjectIdentifier(runner)
        let progress: (running: Bool, fraction: Double?) =
            switch state.execution {
            case .running(let fraction): (true, fraction)
            case .idle, .succeeded, .failed: (false, nil)
            }
        let showsProgress = progress.running && presentation.showsProgress
        let indicator = ProgressView(value: progress.fraction).progressViewStyle(.circular).controlSize(.mini).accessibilityHidden(true)
        let value: Text? =
            switch (state.execution, state.statusMessage) {
            case (.idle, _), (.succeeded, _): nil
            case (.running, let message?): Text(verbatim: message)
            case (.running(let fraction?), nil): Text(fraction, format: .percent)
            case (.running(nil), nil): Text("In progress", bundle: .module)
            case (.failed(let failure), _): Text(verbatim: failure.localizedDescription)
            }
        let start: @MainActor () -> Bool = { [weak runner, isEnabled, concurrency, action, onFailure] in
            runner?.start(isEnabled: isEnabled, policy: concurrency, action: action) { outcome in
                switch outcome {
                case .some(.success), nil: break
                case .some(.failure(let failure)): onFailure?(failure)
                }
            } ?? false
        }
        runner.triggerAction = start
        return Button(role: role) {
            _ = start()
        } label: {
            switch (presentation.preservesWidthWhileLoading, showsProgress) {
            case (true, _): label.opacity(showsProgress ? 0 : 1).overlay { showsProgress ? indicator : nil }
            case (false, false): label
            case (false, true): indicator
            }
        }.disabled(!runner.canStart(isEnabled: isEnabled, policy: concurrency)).accessibilityLabel { existing in
            switch state.execution {
            case .running where showsProgress: label
            default: existing
            }
        }.accessibilityValue(value ?? Text(verbatim: ""), isEnabled: value != nil).environment(\.actionExecution, state.execution).environment(\.actionStatusMessage, state.statusMessage).onChange(
            of: registration, initial: true
        ) { [weak runner] previous, current in
            let released = previous.center !== current.center || previous.id != current.id ? previous.id : nil
            switch (released, previous.center) {
            case (let id?, let center?): center.unregister(id, owner: owner)
            default: break
            }
            switch (current.id, current.center) {
            case (let id?, let center?): center.register(id, owner: owner) { [weak runner] in runner?.triggerAction?() ?? false }
            default: break
            }
        }.onDisappear {
            switch (triggerID, triggerCenter) {
            case (let id?, let center?): center.unregister(id, owner: owner)
            default: break
            }
            (cancelsOnDisappear ? runner : nil)?.cancel()
        }
    }
}

extension AsyncActionButton where Label == Text {
    public init(
        _ title: LocalizedStringResource, role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, triggerID: ActionTriggerID? = nil, cancelsOnDisappear: Bool = false,
        onFailure: (@MainActor (Failure) -> Void)? = nil, action: @escaping @MainActor () async throws(Failure) -> Void
    ) { self.init(role: role, concurrency: concurrency, triggerID: triggerID, cancelsOnDisappear: cancelsOnDisappear, onFailure: onFailure, action: action) { Text(title) } }
}

struct CopyFeedbackButton: View {
    // --- [STATE]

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

    // --- [BODY]

    var body: some View {
        Button {
            copied = action() ? UUID() : nil
        } label: {
            Label {
                title
            } icon: {
                SystemSymbol(copied == nil ? "doc.on.doc" : "checkmark").resolved.image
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
            SystemSymbol(systemImage).resolved.image
        }.labelStyle(.iconOnly).frame(minWidth: target, minHeight: target).contentShape(.interaction, Rectangle())
    }
}
