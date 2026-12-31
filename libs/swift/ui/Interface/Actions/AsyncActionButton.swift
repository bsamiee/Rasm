internal import Accessibility
internal import CasePathsCore
internal import Clocks
internal import Concurrency
internal import Encoding
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct AsyncActionButton<Label: View, Failure: Error>: View {
    private struct Callbacks {
        let action: @MainActor (ProgressManager) async throws(Failure) -> Void
        let onFailure: (@MainActor (Failure) -> Void)?
    }

    private struct Attachment: Equatable {
        let callbacks: Reference<Callbacks>
        let run: ObjectIdentifier
        let concurrency: ActionConcurrencyPolicy
        let isEnabled: Bool
        let cancelsOnDisappear: Bool
        let failureHandler: Reference<@MainActor (any Error) -> Void>?
    }

    private enum Indication {
        case hidden
        case held
        case released
    }

    private struct IndicatedAttempt: Equatable {
        let id: ObjectIdentifier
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
    @State private var indication = Indication.hidden
    @State private var isHovered = false

    public init(
        role: ButtonRole? = nil, concurrency: ActionConcurrencyPolicy = .ignoreWhileRunning, run: ActionRun? = nil, cancelsOnDisappear: Bool = false, onFailure: (@MainActor (Failure) -> Void)? = nil,
        action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Void, @ContentBuilder label: () -> Label
    ) {
        self.role = role
        self.concurrency = concurrency
        given = run
        self.cancelsOnDisappear = cancelsOnDisappear
        callbacks = Reference(Callbacks(action: action, onFailure: onFailure))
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
        let status = run.statusMessage
        let isRunning = run.isRunning
        let isIndicated = indication != .hidden && presentation.indicator != nil
        let isStoppable = concurrency == .cancelWhileRunning && isRunning
        let value: Text? =
            switch (execution, status) {
            case (.idle, _), (.succeeded, _): nil
            case (.running, let message?), (.failed, let message?): Text(verbatim: message)
            case (.running(let fraction?), nil): Text(fraction, format: .percent.precision(.fractionLength(0)).rounded(rule: .down))
            case (.running(nil), nil): Text(.inProgress)
            case (.failed, nil): nil
            }
        let attachment = Attachment(
            callbacks: callbacks, run: ObjectIdentifier(run), concurrency: concurrency, isEnabled: isEnabled, cancelsOnDisappear: cancelsOnDisappear, failureHandler: failureHandler)
        let attempt = presentation.indicator.flatMap { indicator in run.progress.map { progress in IndicatedAttempt(id: ObjectIdentifier(progress), indicator: indicator) } }
        let start = launch(for: run, owner: owner)
        let shake = presentation.feedback.failure ?? .init(amplitude: 0, cycles: 0)
        return Button(role: role) {
            _ = start()
        } label: {
            ActionLabel(progress: run.progress, isIndicated: isIndicated, isStoppable: isStoppable, isHovered: isHovered, title: label)
        }.accessibilityAddTraits(isRunning ? .updatesFrequently : []).accessibilityLabel { existing in
            isStoppable ? Text(.stop) : nil
            switch presentation.indicator?.placement {
            case .inPlaceOfLabel? where isIndicated: label
            case .inPlaceOfLabel?, .beside?, nil: existing
            }
        }.shake(shake.amplitude, cycles: shake.cycles, duration: shake.duration, trigger: run.failures).onHoverIntent { isInside in isHovered = isInside }.accessibilityValue(
            value ?? Text(verbatim: ""), isEnabled: value != nil
        ).environment(\.actionExecution, execution).environment(\.actionStatusMessage, status).task(id: attempt) {
            switch attempt?.indicator {
            case let indicator?: try? await show(indicator, for: run)
            case nil: indication = .hidden
            }
        }.onChange(of: isRunning) { indication = indication == .released ? .hidden : indication }.onAppear { run.attach(owner, action: start) }.onChange(of: attachment) { _, _ in
            run.attach(owner, action: start)
        }.onDisappear {
            indication = .hidden
            run.detach(owner)
        }.id(ObjectIdentifier(run))
    }

    private func show(_ indicator: ActionPresentation.Indicator, for run: ActionRun) async throws(any Error) {
        try await clock.sleep(for: indication == .hidden ? indicator.delay : .zero)
        try Task.checkCancellation()
        indication = run.isRunning && indication == .hidden ? .held : indication
        try await clock.sleep(for: indicator.minimumDuration)
        try Task.checkCancellation()
        indication = run.isRunning ? .released : .hidden
    }

    private func launch(for run: ActionRun, owner: ObjectIdentifier) -> @MainActor () -> Bool {
        let leaving = cancelsOnDisappear ? owner : nil
        return { [weak run, isEnabled, concurrency, callbacks, failureHandler] in
            isEnabled
                && run?.start(concurrency, owner: leaving, action: callbacks.value.action) { outcome in outcome?.failure?.announce(to: callbacks.value.onFailure ?? failureHandler?.value) } == true
        }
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

private struct ActionLabel<Title: View>: View {
    let progress: ProgressManager?
    let isIndicated: Bool
    let isStoppable: Bool
    let isHovered: Bool
    let title: Title

    @Environment(\.actionExecution) private var execution
    @Environment(\.actionPresentation) private var presentation
    @Environment(\.buttonMetrics) private var metrics
    @Environment(\.configuredTheme.spacing) private var spacing
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        switch presentation.indicator?.placement {
        case .beside(let edge)?:
            HStack(spacing: spacing.xs) {
                place(edge == .leading ? marker : nil)
                title
                place(edge == .trailing ? marker : nil)
            }
        case .inPlaceOfLabel(false)? where isIndicated: indicator
        case .inPlaceOfLabel?, nil:
            HStack(spacing: spacing.xs) {
                warning
                title
            }.opacity(isIndicated ? 0 : 1).overlay { isIndicated ? indicator : nil }
        }
    }

    @ContentBuilder private var marker: some View { if isIndicated { indicator } else { warning } }

    private var indicator: some View {
        let fraction =
            switch execution {
            case .running(let fraction): fraction
            case .succeeded: progress?.determinateFraction.map { _ in 1.0 }
            case .idle, .failed: progress?.determinateFraction
            }
        return presentation.indicator.map { look in
            ZStack {
                switch (isStoppable && (isHovered || isFocused), fraction) {
                case (true, _): SystemSymbol(look.stopSymbol).resolved.image
                case (false, let value?): ProgressView(value: value).progressViewStyle(.circular).controlSize(look.controlSize)
                case (false, nil): ProgressView().progressViewStyle(.circular).controlSize(look.controlSize)
                }
            }.accessibilityHidden(true)
        }
    }

    private var warning: some View {
        let symbol = execution.is(\.failed) ? presentation.failureSymbol : nil
        return symbol.map { name in SystemSymbol(name).resolved.image.accessibilityHidden(true) }
    }

    private func place(_ marker: (some View)?) -> some View {
        let extent = metrics.minimumDimension - 2 * metrics.padding.height
        return SwiftUI.Color.clear.frame(width: extent, height: extent).overlay { marker }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Error {
    @MainActor fileprivate func announce(to handler: (@MainActor (Self) -> Void)?) {
        AccessibilityNotification.Announcement(AttributedString(localizedDescription, attributes: AttributeContainer.accessibilitySpeechAnnouncementPriority(.high))).post()
        handler?(self)
    }
}

extension EnvironmentValues {
    @Entry public var actionExecution: ExecutionState<any Error> = .idle
    @Entry public var actionStatusMessage: String?

    @Entry var actionFailureHandler: Reference<@MainActor (any Error) -> Void>?
}

extension View { public func onActionFailure(perform report: @escaping @MainActor (any Error) -> Void) -> some View { environment(\.actionFailureHandler, Reference(report)) } }
