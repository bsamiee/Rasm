internal import Accessibility
internal import CasePathsCore
internal import Clocks
internal import Concurrency
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct AsyncActionButton<Label: View, Failure: Error>: View {
    private struct Callbacks {
        let action: @MainActor (ProgressManager) async throws(Failure) -> Void
        let onSuccess: @MainActor () -> Void
        let onFailure: (@MainActor (Failure) -> Void)?
    }

    private struct Attachment: Equatable {
        let callbacks: Reference<Callbacks>
        let concurrency: ActionConcurrencyPolicy
        let isEnabled: Bool
        let cancelsOnDisappear: Bool
        let failureHandler: Reference<@MainActor (any Error) -> Void>?
        let priority: AttributeScopes.AccessibilityAttributes.AnnouncementPriorityAttribute.Value?

        @MainActor func launch(for run: ActionRun, owner: ObjectIdentifier) -> @MainActor () -> Bool {
            let report: (@MainActor (Failure) -> Void)? = callbacks.value.onFailure ?? failureHandler?.value
            let lifetime = cancelsOnDisappear ? owner : nil
            return { [weak run, callbacks = callbacks.value, priority, concurrency, isEnabled] in
                isEnabled
                    && run?.start(
                        concurrency, owner: lifetime, action: callbacks.action, onSuccess: callbacks.onSuccess,
                        onFailure: { error in
                            priority.map { priority in
                                AccessibilityNotification.Announcement(AttributedString(error.localizedDescription, attributes: AttributeContainer.accessibilitySpeechAnnouncementPriority(priority)))
                            }?.post()
                            report?(error)
                        }, onCancel: {}) == true
            }
        }
    }

    private struct IndicatedAttempt: Equatable {
        let id: ObjectIdentifier
        let isRunning: Bool
        let indicator: ActionPresentation.Indicator
    }

    private let role: ButtonRole?
    private let concurrency: ActionConcurrencyPolicy
    private let given: ActionRun?
    private let cancelsOnDisappear: Bool
    private let callbacks: Reference<Callbacks>
    private let label: Label

    @Environment(\.actionPresentation) private var presentation
    @Environment(\.actionFailureHandler) private var failureHandler
    @Environment(\.continuousClock) private var clock
    @Environment(\.isEnabled) private var isEnabled

    @State private var held = ActionRun()
    @State private var indication: (clock: AnyClock<Duration>, start: AnyClock<Duration>.Instant)?

    public init(
        role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, run: ActionRun? = nil, cancelsOnDisappear: Bool = false, onSuccess: @escaping @MainActor () -> Void = {},
        onFailure: (@MainActor (Failure) -> Void)? = nil, action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Void, @ContentBuilder label: () -> Label
    ) {
        self.role = role
        self.concurrency = concurrency
        given = run
        self.cancelsOnDisappear = cancelsOnDisappear
        callbacks = Reference(Callbacks(action: action, onSuccess: onSuccess, onFailure: onFailure))
        self.label = label()
    }

    public init(
        role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, run: ActionRun? = nil, cancelsOnDisappear: Bool = false, onSuccess: @escaping @MainActor () -> Void = {},
        onFailure: (@MainActor (Failure) -> Void)? = nil, action: @escaping @MainActor () async throws(Failure) -> Void, @ContentBuilder label: () -> Label
    ) {
        self.init(
            role: role, concurrency: concurrency, run: run, cancelsOnDisappear: cancelsOnDisappear, onSuccess: onSuccess, onFailure: onFailure,
            action: { _ async throws(Failure) in try await action() }, label: label)
    }

    public var body: some View {
        let run = given ?? held
        let owner = ObjectIdentifier(held)
        let execution = run.execution
        let status = run.statusMessage
        let isRunning = run.isRunning
        let isIndicated = indication != nil && presentation.indicator != nil
        let isStoppable = concurrency == .cancelWhileRunning && isRunning
        let value: Text? =
            switch (execution, status) {
            case (.idle, _), (.succeeded, _), (.failed, nil): nil
            case (.running, let message?), (.failed, let message?): Text(verbatim: message)
            case (.running(let fraction?), nil): Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
            case (.running(nil), nil): Text(.inProgress)
            }
        let attachment = Attachment(
            callbacks: callbacks, concurrency: concurrency, isEnabled: isEnabled, cancelsOnDisappear: cancelsOnDisappear, failureHandler: failureHandler,
            priority: presentation.failureAnnouncementPriority)
        let attempt = presentation.indicator.flatMap { indicator in run.progress.map { progress in IndicatedAttempt(id: ObjectIdentifier(progress), isRunning: isRunning, indicator: indicator) } }
        let start = attachment.launch(for: run, owner: owner)
        let shake = presentation.feedback.failure ?? .init(amplitude: 0, cycles: 0)
        return Button(role: role) {
            _ = start()
        } label: {
            ActionLabel(progress: run.progress, isIndicated: isIndicated, isStoppable: isStoppable, title: label)
        }.accessibilityAddTraits(isRunning ? .updatesFrequently : []).accessibilityLabel { existing in
            switch (isStoppable, presentation.indicator?.placement) {
            case (true, _): Text(.stop)
            case (false, .inPlaceOfLabel?) where isIndicated: label
            case (false, .inPlaceOfLabel?), (false, .beside?), (false, nil): existing
            }
        }.shake(shake.amplitude, cycles: shake.cycles, duration: shake.duration, playback: .trigger(run.failures)).accessibilityValue(value ?? Text(verbatim: ""), isEnabled: value != nil).environment(
            \.actionExecution, execution
        ).environment(\.actionStatusMessage, status).task(id: attempt) {
            do {
                switch (attempt, indication) {
                case (let attempt?, nil) where attempt.isRunning:
                    let timeline = clock.timeline
                    try await timeline.sleep(for: attempt.indicator.delay)
                    let current = run.isRunning && run.progress.map(ObjectIdentifier.init) == attempt.id
                    indication = !Task.isCancelled && current ? (timeline, timeline.now) : indication
                case (let attempt?, let visible?) where !attempt.isRunning:
                    try await visible.clock.sleep(until: visible.start.advanced(by: attempt.indicator.minimumDuration))
                    indication = Task.isCancelled || run.isRunning ? indication : nil
                case (nil, _): indication = nil
                case (.some, _): return
                }
            } catch let error where Task.isCancelled || error.isCancellation { return } catch {
                indication = nil
                failureHandler?.value(error)
            }
        }.onChange(of: attachment, initial: true) { run.attach(owner, action: start) }.onDisappear {
            indication = nil
            run.detach(owner)
        }.id(ObjectIdentifier(run))
    }
}

extension AsyncActionButton where Label == Text {
    public init(
        _ title: LocalizedStringResource, role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, run: ActionRun? = nil, cancelsOnDisappear: Bool = false,
        onSuccess: @escaping @MainActor () -> Void = {}, onFailure: (@MainActor (Failure) -> Void)? = nil, action: @escaping @MainActor () async throws(Failure) -> Void
    ) { self.init(role: role, concurrency: concurrency, run: run, cancelsOnDisappear: cancelsOnDisappear, onSuccess: onSuccess, onFailure: onFailure, action: action) { Text(title) } }

    public init(
        _ title: LocalizedStringResource, role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, run: ActionRun? = nil, cancelsOnDisappear: Bool = false,
        onSuccess: @escaping @MainActor () -> Void = {}, onFailure: (@MainActor (Failure) -> Void)? = nil, action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Void
    ) { self.init(role: role, concurrency: concurrency, run: run, cancelsOnDisappear: cancelsOnDisappear, onSuccess: onSuccess, onFailure: onFailure, action: action) { Text(title) } }
}

private struct ActionLabel<Title: View>: View {
    let progress: ProgressManager?
    let isIndicated: Bool
    let isStoppable: Bool
    let title: Title

    @State private var isHovered = false

    @Environment(\.actionHover) private var inheritedHover
    @Environment(\.actionExecution) private var execution
    @Environment(\.actionPresentation) private var presentation
    @Environment(\.buttonMetrics) private var metrics
    @Environment(\.configuredTheme) private var theme
    @Environment(\.isFocused) private var isFocused

    var body: some View { content.onHoverIntent(dwell: { .immediate }, isEnabled: isStoppable && inheritedHover == nil, { isHovered = $0 }) }

    @ContentBuilder private var content: some View {
        switch presentation.indicator?.placement {
        case .beside(let edge)?:
            HStack(spacing: theme.spacing.xs) {
                edge == .leading ? marker : nil
                title
                edge == .trailing ? marker : nil
            }
        case .inPlaceOfLabel(false)? where isIndicated: indicator
        case .inPlaceOfLabel?, nil:
            HStack(spacing: theme.spacing.xs) {
                warning
                title
            }.opacity(isIndicated ? 0 : 1).overlay { isIndicated ? indicator : nil }
        }
    }

    private var marker: some View {
        let extent = max(0, metrics.minimumDimension - 2 * metrics.padding.height)
        return SwiftUI.Color.clear.frame(width: extent, height: extent).overlay {
            isIndicated ? indicator : nil
            isIndicated ? nil : warning
        }
    }

    private var indicator: some View {
        let fraction =
            switch execution {
            case .running(let fraction): fraction
            case .succeeded: progress?.determinateFraction.map { _ in 1.0 }
            case .idle, .failed: progress?.determinateFraction
            }
        return presentation.indicator.map { look in
            ZStack {
                switch (isStoppable && ((inheritedHover ?? isHovered) || isFocused), look.isCircular) {
                case (true, _): (look.stopSymbol ?? theme.symbols.close).resolved.image
                case (false, true): ProgressView(value: fraction).progressViewStyle(.circular)
                case (false, false): ProgressView(value: fraction)
                }
            }.controlSize(look.controlSize).accessibilityHidden(true)
        }
    }

    private var warning: some View {
        let symbol = execution.is(\.failed) ? presentation.failureSymbol : nil
        return symbol.map { symbol in symbol.resolved.image.accessibilityHidden(true) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var actionExecution: ExecutionState<any Error> = .idle
    @Entry public var actionStatusMessage: String?

    @Entry var actionFailureHandler: Reference<@MainActor (any Error) -> Void>?
}

extension View { public func onActionFailure(perform report: @escaping @MainActor (any Error) -> Void) -> some View { environment(\.actionFailureHandler, Reference(report)) } }
