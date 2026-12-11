public import Appearance
public import Foundation
public import Interaction
internal import Motion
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

public struct ActionPresentation: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var prominence: ControlProminence
    public var shape: ControlShape
    public var surface: SurfaceTier?
    public var preservesWidthWhileLoading: Bool
    public var showsProgress: Bool

    public init(
        prominence: ControlProminence = .standard,
        shape: ControlShape = .automatic,
        surface: SurfaceTier? = nil,
        preservesWidthWhileLoading: Bool = true,
        showsProgress: Bool = true,
    ) {
        self.prominence = prominence
        self.shape = shape
        self.surface = surface
        self.preservesWidthWhileLoading = preservesWidthWhileLoading
        self.showsProgress = showsProgress
    }
}

public struct ActionTriggerID: Hashable, Sendable {
    public let id: AnyHashableSendable
    public let namespace: Namespace.ID

    public init<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) {
        self.id = AnyHashableSendable(id)
        self.namespace = namespace
    }
}

public struct AnyHashableSendable: Hashable, Sendable {
    private let base: any Hashable & Sendable

    public init<Value: Hashable & Sendable>(_ value: Value) {
        base = value
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        AnyHashable(lhs.base) == AnyHashable(rhs.base)
    }

    public func hash(into hasher: inout Hasher) {
        AnyHashable(base).hash(into: &hasher)
    }

    public func unwrap<Value>(as _: Value.Type = Value.self) -> Value? {
        base as? Value
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor
@Observable
public final class ActionProgress {
    public private(set) var fractionCompleted: Double?
    public private(set) var statusMessage: String?

    public init(fractionCompleted: Double? = nil, statusMessage: String? = nil) {
        update(fraction: fractionCompleted, message: statusMessage)
    }

    public func update(fraction: Double?, message: String? = nil) {
        fractionCompleted = fraction.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        statusMessage = message
    }

    public func reset() { update(fraction: nil) }
}

@MainActor
@Observable
public final class ActionTriggerCenter {
    // --- [STATE]

    @ObservationIgnored private var handlers: [ActionTriggerID: (owner: ObjectIdentifier?, action: @MainActor () -> Void)] = [:]

    public init() {}

    // --- [TRIGGERS]

    public func register(_ key: ActionTriggerID, action: @escaping @MainActor () -> Void) {
        handlers[key] = (nil, action)
    }

    public func unregister(_ key: ActionTriggerID) {
        handlers.removeValue(forKey: key)
    }

    @discardableResult
    public func trigger(_ key: ActionTriggerID) -> Bool {
        guard let handler = handlers[key] else { return false }
        handler.action()
        return true
    }

    @discardableResult
    public func trigger<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> Bool {
        trigger(ActionTriggerID(id, in: namespace))
    }

    fileprivate func register(_ key: ActionTriggerID, owner: ObjectIdentifier, action: @escaping @MainActor () -> Void) {
        handlers[key] = (owner, action)
    }

    fileprivate func unregister(_ key: ActionTriggerID, owner: ObjectIdentifier) {
        if handlers[key]?.owner == owner { unregister(key) }
    }
}

@MainActor
@Observable
private final class AsyncActionRunner<Failure: Error & Sendable> {
    // --- [STATE]

    private enum Phase {
        case idle
        case running(ActionProgress, Task<Void, Never>)
        case succeeded
        case failed(Failure)
    }

    private var phase: Phase = .idle

    var presentation: (execution: ExecutionState<any Error>, statusMessage: String?) {
        switch phase {
            case .idle: (.idle, nil)
            case .running(let progress, _): (.running(progress: progress.fractionCompleted), progress.statusMessage)
            case .succeeded: (.succeeded, nil)
            case .failed(let failure): (.failed(failure), nil)
        }
    }

    // --- [EXECUTION]

    func start(
        policy: ActionConcurrencyPolicy,
        action: @escaping @MainActor (ActionProgress) async throws(Failure) -> Void,
        onFailure: (@MainActor (Failure) -> Void)?,
    ) {
        if case .running(_, let task) = phase {
            guard policy == .restartLatest else { return }
            task.cancel()
        }
        let progress = ActionProgress()
        let task = Task { @MainActor in
            let outcome: Result<Void, Failure>
            do throws(Failure) {
                try await action(progress)
                outcome = .success(())
            } catch {
                outcome = .failure(error)
            }
            guard case .running(let current, _) = phase, current === progress else { return }
            switch outcome {
                case .success: phase = Task.isCancelled ? .idle : .succeeded
                case .failure(let failure) where failure is CancellationError: phase = .idle
                case .failure(let failure):
                    phase = .failed(failure)
                    onFailure?(failure)
            }
        }
        phase = .running(progress, task)
    }

    func cancel() {
        guard case .running(_, let task) = phase else { return }
        phase = .idle
        task.cancel()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var actionExecution: ExecutionState<any Error> = .idle
    @Entry public var actionStatusMessage: String?
    @Entry public var actionPresentation: ActionPresentation = .standard
    @Entry public var actionTriggerCenter: ActionTriggerCenter?
}

extension View {
    public func actionPresentation(_ presentation: ActionPresentation) -> some View {
        environment(\.actionPresentation, presentation)
    }

    public func actionTriggerCenter(_ center: ActionTriggerCenter) -> some View {
        environment(\.actionTriggerCenter, center)
    }
}

extension ButtonStyle where Self == SurfaceButtonStyle {
    public static var surface: Self { Self() }

    public static func surface(_ tier: SurfaceTier, shape: ControlShape = .automatic) -> Self {
        Self(tier: tier, shape: shape)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct SurfaceButtonStyle: ButtonStyle {
    // --- [STATE]

    private let explicitTier: SurfaceTier?
    private let explicitShape: ControlShape?

    @Environment(\.theme) private var theme
    @Environment(\.actionExecution) private var actionExecution
    @Environment(\.actionStatusMessage) private var statusMessage
    @Environment(\.actionPresentation) private var presentation
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.motionPolicy) private var motionPolicy

    public init(tier: SurfaceTier? = nil, shape: ControlShape? = nil) {
        explicitTier = tier
        explicitShape = shape
    }

    // --- [BODY]

    @ContentBuilder
    public func makeBody(configuration: Configuration) -> some View {
        Group {
            switch explicitShape ?? presentation.shape {
                case .automatic, .rounded:
                    button(configuration, in: theme.radii.concentricShape(tier: .control))
                        .focusVisibleRing(isFocused: isFocused)
                case .capsule:
                    button(configuration, in: Capsule())
                        .focusVisibleRing(isFocused: isFocused, in: Capsule())
                case .circle:
                    button(configuration, in: Circle())
                        .focusVisibleRing(isFocused: isFocused, in: Circle())
            }
        }
        .trackFocusModality()
    }

    private func button(_ configuration: Configuration, in outline: some Shape) -> some View {
        let appearance = self.appearance(for: configuration)
        let metrics = sizeMetrics
        let progress: Double? =
            switch actionExecution {
                case .running(let fraction): fraction
                case .idle, .succeeded, .failed: nil
            }
        let showsProgress = if case .running = actionExecution { presentation.showsProgress } else { false }
        let accessibilityValue = accessibilityExecutionValue
        let isCircle = (explicitShape ?? presentation.shape) == .circle
        let layout = isCircle ? AnyLayout(SquareControlLayout()) : AnyLayout(ZStackLayout())
        return layout {
            if !showsProgress || presentation.preservesWidthWhileLoading {
                configuration.label.opacity(showsProgress ? 0 : 1)
            }
            if showsProgress {
                ProgressView(value: progress)
                    .progressViewStyle(.circular)
                    .controlSize(.mini)
                    .accessibilityHidden(true)
            }
        }
        .font(metrics.font)
        .foregroundStyle(appearance.foreground)
        .padding(.horizontal, isCircle ? metrics.verticalPadding : metrics.horizontalPadding)
        .padding(.vertical, metrics.verticalPadding)
        .surface(appearance.tier, in: outline)
        .interactiveControl(execution: actionExecution, isPressed: configuration.isPressed, in: outline)
        .focusEffectDisabled()
        .scaleEffect(configuration.isPressed && motionPolicy.permitsSpatialMotion ? 0.98 : 1.0)
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: configuration.isPressed)
        .accessibilityLabel { existing in
            if showsProgress { configuration.label } else { existing }
        }
        .accessibilityValue(accessibilityValue ?? Text(verbatim: ""), isEnabled: accessibilityValue != nil)
    }

    // --- [APPEARANCE]

    private var sizeMetrics: (horizontalPadding: CGFloat, verticalPadding: CGFloat, font: Font) {
        let spacing = theme.spacing
        return switch controlSize {
            case .mini: (spacing.xs + spacing.xxs, spacing.xxs, theme.typography.caption)
            case .small: (spacing.sm, spacing.xs, theme.typography.subheadline)
            case .regular: (spacing.md, spacing.xs + spacing.xxs, theme.typography.body)
            case .large: (spacing.lg, spacing.sm, theme.typography.headline)
            case .extraLarge: (spacing.lg + spacing.xs, spacing.sm + spacing.xxs, theme.typography.title3)
            @unknown default: (spacing.md, spacing.xs + spacing.xxs, theme.typography.body)
        }
    }

    private func appearance(for configuration: Configuration) -> (tier: SurfaceTier, foreground: SwiftUI.Color) {
        let prominence = configuration.role == .destructive ? ControlProminence.destructive : presentation.prominence
        let tier: SurfaceTier =
            switch (explicitTier ?? presentation.surface, isEnabled, prominence) {
                case (let explicit?, _, _): explicit
                case (nil, false, _): .control(interactivity: .passive)
                case (nil, true, .destructive): .accent(theme.colors.destructive)
                case (nil, true, .prominent): .accent(theme.colors.accent)
                case (nil, true, .subtle): .selection(strength: configuration.isPressed ? .pressed : .hover)
                case (nil, true, .standard): .control()
            }
        let ink =
            switch (isEnabled, actionExecution, prominence) {
                case (false, _, _): theme.colors.disabled
                case (true, .failed, _): theme.colors.destructive
                case (true, _, .subtle): theme.colors.secondary
                case (true, _, _): appearsActive ? theme.colors.primary : theme.colors.secondary
            }
        let foreground =
            switch tier {
                case .accent(let tint): SwiftUI.Color(theme.colors.foreground(ink, on: tint ?? theme.colors.accent))
                case .opaque(let role): SwiftUI.Color(theme.colors.foreground(ink, on: theme.colors[role]))
                default: ink.swiftUIColor
            }
        return (tier, foreground)
    }

    private var accessibilityExecutionValue: Text? {
        switch (actionExecution, statusMessage) {
            case (.idle, _), (.succeeded, _): nil
            case (.running, let message?): Text(verbatim: message)
            case (.running(let fraction?), nil): Text(fraction, format: .percent)
            case (.running(nil), nil): Text("In progress", bundle: .module)
            case (.failed(let failure), _): Text(verbatim: failure.localizedDescription)
        }
    }
}

private struct SquareControlLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache _: inout ()) -> CGSize {
        let finiteProposal = ProposedViewSize(
            width: proposal.width.flatMap { width in width.isFinite ? width : nil },
            height: proposal.height.flatMap { height in height.isFinite ? height : nil },
        )
        let side =
            subviews.map { subview in
                let size = subview.sizeThatFits(finiteProposal)
                return max(size.width, size.height)
            }.max() ?? 0
        return CGSize(width: side, height: side)
    }

    func placeSubviews(in bounds: CGRect, proposal _: ProposedViewSize, subviews: Subviews, cache _: inout ()) {
        for subview in subviews {
            subview.place(at: CGPoint(x: bounds.midX, y: bounds.midY), anchor: .center, proposal: ProposedViewSize(bounds.size))
        }
    }
}

public struct AsyncActionButton<Label: View, Failure: Error & Sendable>: View {
    // --- [STATE]

    private struct TriggerRegistration: Equatable {
        let id: ActionTriggerID?
        let center: ActionTriggerCenter?
        let revision: UUID
        let isEnabled: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.center === rhs.center && lhs.revision == rhs.revision && lhs.isEnabled == rhs.isEnabled
        }
    }

    private let role: ButtonRole?
    private let concurrency: ActionConcurrencyPolicy
    private let triggerID: ActionTriggerID?
    private let cancelsOnDisappear: Bool
    private let action: @MainActor (ActionProgress) async throws(Failure) -> Void
    private let onFailure: (@MainActor (Failure) -> Void)?
    private let label: Label
    private let revision = UUID()

    @Environment(\.actionTriggerCenter) private var triggerCenter
    @Environment(\.isEnabled) private var isEnabled
    @State private var runner = AsyncActionRunner<Failure>()

    public init(
        role: ButtonRole? = nil,
        concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning,
        triggerID: ActionTriggerID? = nil,
        cancelsOnDisappear: Bool = false,
        onFailure: (@MainActor (Failure) -> Void)? = nil,
        action: @escaping @MainActor (ActionProgress) async throws(Failure) -> Void,
        @ContentBuilder label: () -> Label,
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
        role: ButtonRole? = nil,
        concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning,
        triggerID: ActionTriggerID? = nil,
        cancelsOnDisappear: Bool = false,
        onFailure: (@MainActor (Failure) -> Void)? = nil,
        action: @escaping @MainActor () async throws(Failure) -> Void,
        @ContentBuilder label: () -> Label,
    ) {
        self.init(
            role: role,
            concurrency: concurrency,
            triggerID: triggerID,
            cancelsOnDisappear: cancelsOnDisappear,
            onFailure: onFailure,
            action: { _ async throws(Failure) in try await action() },
            label: label,
        )
    }

    // --- [BODY]

    public var body: some View {
        let presentation = runner.presentation
        let registration = TriggerRegistration(id: triggerID, center: triggerCenter, revision: revision, isEnabled: isEnabled)
        let owner = ObjectIdentifier(runner)
        Button(role: role, action: start) { label }
            .environment(\.actionExecution, presentation.execution)
            .environment(\.actionStatusMessage, presentation.statusMessage)
            .onChange(of: registration, initial: true) { previous, current in
                if previous.center !== current.center || previous.id != current.id, let id = previous.id {
                    previous.center?.unregister(id, owner: owner)
                }
                if let id = current.id {
                    if current.isEnabled {
                        current.center?.register(id, owner: owner, action: start)
                    } else {
                        current.center?.unregister(id, owner: owner)
                    }
                }
            }
            .onDisappear {
                if let triggerID { triggerCenter?.unregister(triggerID, owner: owner) }
                if cancelsOnDisappear { runner.cancel() }
            }
    }

    // --- [INTERACTION]

    private var start: @MainActor () -> Void {
        { [runner, isEnabled, concurrency, action, onFailure] in
            guard isEnabled else { return }
            runner.start(policy: concurrency, action: action, onFailure: onFailure)
        }
    }
}

extension AsyncActionButton where Label == Text {
    public init(
        _ title: LocalizedStringResource,
        role: ButtonRole? = nil,
        concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning,
        triggerID: ActionTriggerID? = nil,
        cancelsOnDisappear: Bool = false,
        onFailure: (@MainActor (Failure) -> Void)? = nil,
        action: @escaping @MainActor () async throws(Failure) -> Void,
    ) {
        self.init(
            role: role,
            concurrency: concurrency,
            triggerID: triggerID,
            cancelsOnDisappear: cancelsOnDisappear,
            onFailure: onFailure,
            action: action,
        ) {
            Text(title)
        }
    }
}

struct CopyFeedbackButton: View {
    // --- [STATE]

    let title: Text
    let action: @MainActor () -> Bool

    @Environment(\.theme) private var theme
    @State private var copied: UUID?

    init(_ title: Text, action: @escaping @MainActor () -> Bool) {
        self.title = title
        self.action = action
    }

    // --- [BODY]

    var body: some View {
        Button {
            copied = action() ? UUID() : nil
        } label: {
            Image(systemName: copied == nil ? "doc.on.doc" : "checkmark")
                .font(theme.typography.caption)
                .foregroundStyle(theme.colors.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(copied == nil ? title : Text("Copied", bundle: .module))
        .task(id: copied) {
            guard let copied else { return }
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            if self.copied == copied { self.copied = nil }
        }
    }
}
