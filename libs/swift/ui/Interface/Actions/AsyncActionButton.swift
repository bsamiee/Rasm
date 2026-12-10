public import Appearance
internal import CasePathsCore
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
        self.fractionCompleted = fractionCompleted.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        self.statusMessage = statusMessage
    }

    public func update(fraction: Double?, message: String? = nil) {
        fractionCompleted = fraction.flatMap { value in value.isFinite ? min(max(value, 0), 1) : nil }
        statusMessage = message
    }

    public func reset() {
        fractionCompleted = nil
        statusMessage = nil
    }
}

@MainActor
@Observable
public final class ActionTriggerCenter {
    @ObservationIgnored private var handlers: [ActionTriggerID: @MainActor () -> Void] = [:]

    public init() {}

    public func register(_ key: ActionTriggerID, action: @escaping @MainActor () -> Void) {
        handlers[key] = action
    }

    public func unregister(_ key: ActionTriggerID) {
        handlers.removeValue(forKey: key)
    }

    @discardableResult
    public func trigger(_ key: ActionTriggerID) -> Bool {
        guard let action = handlers[key] else { return false }
        action()
        return true
    }

    @discardableResult
    public func trigger<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> Bool {
        trigger(ActionTriggerID(id, in: namespace))
    }
}

@MainActor
@Observable
private final class AsyncActionRunner<Failure: Error & Sendable> {
    private(set) var execution: ExecutionState<Failure> = .idle
    let progress = ActionProgress()

    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var activeGeneration: UInt64 = 0
    @ObservationIgnored private var latestPolicy: ActionConcurrencyPolicy
    @ObservationIgnored private var latestAction: @MainActor (ActionProgress) async throws(Failure) -> Void
    @ObservationIgnored private var onFailure: (@MainActor (Failure) -> Void)?

    init(
        policy: ActionConcurrencyPolicy,
        action: @escaping @MainActor (ActionProgress) async throws(Failure) -> Void,
        onFailure: (@MainActor (Failure) -> Void)?,
    ) {
        latestPolicy = policy
        latestAction = action
        self.onFailure = onFailure
    }

    isolated deinit {
        activeTask?.cancel()
    }

    func update(
        policy: ActionConcurrencyPolicy,
        action: @escaping @MainActor (ActionProgress) async throws(Failure) -> Void,
        onFailure: (@MainActor (Failure) -> Void)?,
    ) {
        latestPolicy = policy
        latestAction = action
        self.onFailure = onFailure
    }

    var isRunning: Bool {
        execution.is(\.running)
    }

    func start() {
        switch (isRunning, latestPolicy) {
            case (true, .ignoreWhileRunning):
                return
            case (true, .restartLatest):
                activeTask?.cancel()
            case (false, _):
                break
        }
        activeGeneration &+= 1
        let generation = activeGeneration
        progress.reset()
        execution = .running(progress: nil)
        let work = latestAction
        let activeProgress = progress
        activeTask = Task { @MainActor [weak self] in
            do throws(Failure) {
                try await work(activeProgress)
                guard !Task.isCancelled, let self, activeGeneration == generation else { return }
                execution = .succeeded
                activeTask = nil
            } catch {
                guard let self, activeGeneration == generation else { return }
                if error is CancellationError {
                    execution = .idle
                } else {
                    execution = .failed(error)
                    onFailure?(error)
                }
                activeTask = nil
            }
        }
    }

    func cancel() {
        activeGeneration &+= 1
        activeTask?.cancel()
        activeTask = nil
        progress.reset()
        execution = .idle
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var actionExecution: ExecutionState<String> = .idle
    @Entry public var actionPresentation: ActionPresentation = .standard
    @Entry public var actionTriggerCenter: ActionTriggerCenter?
}

extension View {
    public func actionPresentation(_ presentation: ActionPresentation) -> some View {
        environment(\.actionPresentation, presentation)
    }

    public func actionPresentation(
        prominence: ControlProminence = .standard,
        shape: ControlShape = .automatic,
        surface: SurfaceTier? = nil,
        preservesWidthWhileLoading: Bool = true,
        showsProgress: Bool = true,
    ) -> some View {
        environment(
            \.actionPresentation,
            ActionPresentation(
                prominence: prominence,
                shape: shape,
                surface: surface,
                preservesWidthWhileLoading: preservesWidthWhileLoading,
                showsProgress: showsProgress,
            ),
        )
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
    private let explicitTier: SurfaceTier?
    private let explicitShape: ControlShape?

    @Environment(\.theme) private var theme
    @Environment(\.actionExecution) private var actionExecution
    @Environment(\.actionPresentation) private var presentation
    @Environment(\.controlSize) private var controlSize
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive
    @Environment(\.motionPolicy) private var motionPolicy

    public init(tier: SurfaceTier? = nil, shape: ControlShape? = nil) {
        explicitTier = tier
        explicitShape = shape
    }

    public func makeBody(configuration: Configuration) -> some View {
        let resolvedShape = explicitShape ?? presentation.shape
        let tier = resolvedTier(role: configuration.role, isPressed: configuration.isPressed)
        let isRunning = actionExecution.is(\.running)
        let progress: Double? =
            switch actionExecution {
                case .running(let fraction): fraction
                case .idle, .succeeded, .failed: nil
            }
        let isFailed = actionExecution.is(\.failed)
        let metrics = sizeMetrics
        let shape = buttonOutline(for: resolvedShape)

        ZStack {
            configuration.label
                .opacity(isRunning && presentation.preservesWidthWhileLoading ? 0 : 1)
            if isRunning, presentation.showsProgress {
                runningIndicator(progress: progress)
            }
        }
        .font(metrics.font)
        .foregroundStyle(foregroundStyle(role: configuration.role, isFailed: isFailed))
        .opacity(isEnabled ? (appearsActive ? 1.0 : 0.85) : 0.45)
        .padding(.horizontal, metrics.horizontalPadding)
        .padding(.vertical, metrics.verticalPadding)
        .surface(tier, in: shape)
        .interactiveControl(
            execution: actionExecution,
            isPressed: configuration.isPressed,
            in: shape,
        )
        .scaleEffect(configuration.isPressed && motionPolicy.permitsSpatialMotion ? 0.98 : 1.0)
        .motionAnimation(theme.motion.animation(for: .micro, policy: motionPolicy), value: configuration.isPressed)
        .accessibilityValue(accessibilityExecutionValue)
    }

    private var sizeMetrics: (horizontalPadding: CGFloat, verticalPadding: CGFloat, font: Font) {
        switch controlSize {
            case .mini: (6, 2, theme.typography.caption)
            case .small: (8, 4, theme.typography.subheadline)
            case .regular: (12, 6, theme.typography.body)
            case .large: (16, 8, theme.typography.headline)
            case .extraLarge: (20, 10, theme.typography.title3)
            @unknown default: (12, 6, theme.typography.body)
        }
    }

    private func resolvedTier(role: ButtonRole?, isPressed: Bool) -> SurfaceTier {
        switch (explicitTier ?? presentation.surface, role, presentation.prominence, isPressed) {
            case (let explicit?, _, _, _):
                explicit
            case (nil, .destructive, _, _), (nil, _, .destructive, _):
                .accent(theme.colors.destructive.swiftUIColor)
            case (nil, _, .prominent, _):
                .accent(theme.colors.accent.swiftUIColor)
            case (nil, _, .subtle, true):
                .selection(strength: .pressed)
            case (nil, _, .subtle, false):
                .selection(strength: .hover)
            case (nil, _, .standard, _):
                .control(isInteractive: isEnabled)
        }
    }

    private func foregroundStyle(role: ButtonRole?, isFailed: Bool) -> AnyShapeStyle {
        switch (role, presentation.prominence, isFailed) {
            case (_, _, true):
                AnyShapeStyle(theme.colors.destructive)
            case (.destructive, _, false), (_, .destructive, false):
                AnyShapeStyle(theme.colors.foreground(theme.colors.primary, on: theme.colors.destructive))
            case (_, .prominent, false):
                AnyShapeStyle(theme.colors.foreground(theme.colors.primary, on: theme.colors.accent))
            case (_, .subtle, false):
                AnyShapeStyle(theme.colors.secondary)
            case (_, .standard, false):
                AnyShapeStyle(theme.colors.primary)
        }
    }

    private func buttonOutline(for controlShape: ControlShape) -> RoundedRectangle {
        let radius: CGFloat =
            switch controlShape {
                case .automatic, .rounded: theme.radii.control
                case .capsule, .circle: theme.radii.pill
            }
        return RoundedRectangle(cornerRadius: radius, style: .continuous)
    }

    @ViewBuilder
    private func runningIndicator(progress: Double?) -> some View {
        if let progress {
            ProgressView(value: progress)
                .progressViewStyle(.circular)
                .controlSize(.mini)
        } else {
            ProgressView()
                .progressViewStyle(.circular)
                .controlSize(.mini)
        }
    }

    private var accessibilityExecutionValue: Text {
        switch actionExecution {
            case .idle, .succeeded: Text(verbatim: "")
            case .running: Text("In progress", bundle: .module)
            case .failed: Text("Failed", bundle: .module)
        }
    }
}

public struct AsyncActionButton<Label: View, Failure: Error & Sendable>: View {
    private let role: ButtonRole?
    private let concurrency: ActionConcurrencyPolicy
    private let triggerID: ActionTriggerID?
    private let action: @MainActor (ActionProgress) async throws(Failure) -> Void
    private let onFailure: (@MainActor (Failure) -> Void)?
    private let label: Label

    @Environment(\.actionTriggerCenter) private var triggerCenter
    @Environment(\.isEnabled) private var isEnabled
    @State private var runner: AsyncActionRunner<Failure>

    public init(
        role: ButtonRole? = nil,
        concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning,
        triggerID: ActionTriggerID? = nil,
        onFailure: (@MainActor (Failure) -> Void)? = nil,
        action: @escaping @MainActor (ActionProgress) async throws(Failure) -> Void,
        @ContentBuilder label: () -> Label,
    ) {
        self.role = role
        self.concurrency = concurrency
        self.triggerID = triggerID
        self.action = action
        self.onFailure = onFailure
        self.label = label()
        _runner = State(initialValue: AsyncActionRunner(policy: concurrency, action: action, onFailure: onFailure))
    }

    public init(
        role: ButtonRole? = nil,
        concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning,
        triggerID: ActionTriggerID? = nil,
        onFailure: (@MainActor (Failure) -> Void)? = nil,
        action: @escaping @MainActor () async throws(Failure) -> Void,
        @ContentBuilder label: () -> Label,
    ) {
        self.init(
            role: role,
            concurrency: concurrency,
            triggerID: triggerID,
            onFailure: onFailure,
            action: { _ async throws(Failure) in try await action() },
            label: label,
        )
    }

    public var body: some View {
        runner.update(policy: concurrency, action: action, onFailure: onFailure)
        let bridgedExecution: ExecutionState<String> =
            switch runner.execution {
                case .idle: .idle
                case .running: .running(progress: runner.progress.fractionCompleted)
                case .succeeded: .succeeded
                case .failed(let error): .failed(error.localizedDescription)
            }

        return Button(role: role) {
            runner.start()
        } label: {
            label
        }
        .disabled(!isEnabled || (runner.isRunning && concurrency == .ignoreWhileRunning))
        .environment(\.actionExecution, bridgedExecution)
        .onChange(of: triggerID, initial: true) { previous, current in
            if let previous, previous != current {
                triggerCenter?.unregister(previous)
            }
            if let current {
                triggerCenter?.register(current) {
                    runner.start()
                }
            }
        }
        .onDisappear {
            if let triggerID {
                triggerCenter?.unregister(triggerID)
            }
            runner.cancel()
        }
    }
}

extension AsyncActionButton where Label == Text {
    public init(
        _ title: LocalizedStringResource,
        role: ButtonRole? = nil,
        concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning,
        triggerID: ActionTriggerID? = nil,
        onFailure: (@MainActor (Failure) -> Void)? = nil,
        action: @escaping @MainActor () async throws(Failure) -> Void,
    ) {
        self.init(role: role, concurrency: concurrency, triggerID: triggerID, onFailure: onFailure, action: action) {
            Text(title)
        }
    }
}
