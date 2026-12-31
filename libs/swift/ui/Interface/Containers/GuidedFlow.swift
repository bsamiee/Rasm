internal import CasePathsCore
public import Foundation
internal import IdentifiedCollections
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GuidedFlowOutcome: Sendable {
    case completed
    case dismissed
}

@MemberwiseInit(.public) public struct GuidedStep<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public var subtitle: LocalizedStringResource? = nil
    public var systemImage: String? = nil
    public var canAdvance: Bool = true
    public var isOptional: Bool = false
}

public struct GuidedFlow<ID: Hashable & Sendable, StepContent: View>: View {
    private let steps: IdentifiedArrayOf<GuidedStep<ID>>

    @Binding private var currentStepID: ID

    private let finishLabel: LocalizedStringResource?
    private let progressLayout: StepProgressLayout?
    private let onAdvance: @MainActor (GuidedStep<ID>) async throws(any Error) -> Void
    private let onFinish: @MainActor (GuidedFlowOutcome) -> Void
    private let stepContent: (GuidedStep<ID>) -> StepContent

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @Environment(\.guidedStepHeading) private var heading
    @Environment(\.guidedStepSubtitle) private var subtitleRole

    @State private var run = ActionRun()
    @State private var accepted: ObjectIdentifier?
    @State private var answer: GuidedFlowOutcome?

    @AccessibilityFocusState private var isTitleFocused: Bool

    public init(
        steps: [GuidedStep<ID>], currentStepID: Binding<ID>, finishLabel: LocalizedStringResource? = nil, progressLayout: StepProgressLayout? = .horizontal,
        onAdvance: @escaping @MainActor (GuidedStep<ID>) async throws(any Error) -> Void = { _ in }, onFinish: @escaping @MainActor (GuidedFlowOutcome) -> Void,
        @ContentBuilder content: @escaping (GuidedStep<ID>) -> StepContent
    ) {
        self.steps = IdentifiedArray(steps, uniquingIDsWith: { first, _ in first })
        _currentStepID = currentStepID
        self.finishLabel = finishLabel
        self.progressLayout = progressLayout
        self.onAdvance = onAdvance
        self.onFinish = onFinish
        self.stepContent = content
    }

    public var body: some View {
        let index = steps.index(id: currentStepID) ?? steps.startIndex
        let active = steps[index...].first
        let next = steps[index...].dropFirst().first
        let header = steps.count > 1 ? progressLayout : nil
        let showsHeader = header != nil

        let scroll = ScrollView(.vertical) {
            active.map { step in
                VStack(alignment: .leading, spacing: theme.spacing.md) {
                    HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
                        step.systemImage.map { name in SystemSymbol(name).resolved.image.textRole(heading).foregroundStyle(theme.colors.accent).accessibilityHidden(true) }
                        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                            Text(step.title).textRole(heading).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader).accessibilityFocused($isTitleFocused)
                            step.subtitle.map { subtitle in Text(subtitle).textRole(subtitleRole).foregroundStyle(theme.colors.secondary) }
                        }.firstTextMidlineGuide(role: heading)
                    }
                    stepContent(step).frame(maxWidth: .infinity, alignment: .leading)
                }.id(step.id).transition(.opacity)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, theme.spacing.contentPadding).padding(.top, showsHeader ? theme.spacing.xs : theme.spacing.contentPadding).padding(
                .bottom, theme.spacing.xs
            ).motionAnimation(.snappy, value: active?.id)
        }.scrollBounceBehavior(.basedOnSize).scrollEdgeEffectStyle(.soft, for: .all).concentricScrollIndicators(edges: showsHeader ? [] : .top)

        scroll.safeAreaBar(edge: .top, spacing: 0) { header.map { progress(at: index, layout: $0) } }.safeAreaBar(edge: .bottom, spacing: 0) {
            actions(for: active, previous: steps[..<index].last, next: next)
        }.fittedScrollHeight().onChange(of: [currentStepID, active?.id], initial: true) { previous, shown in
            currentStepID = active?.id ?? currentStepID
            isTitleFocused = previous.last != shown.last
            restart()
        }.onChange(of: accepted) { _, attempt in
            let isCurrent = attempt != nil && attempt == run.progress.map(ObjectIdentifier.init) && active?.id == currentStepID && active?.canAdvance == true && answer == nil
            accepted = nil
            switch next {
            case let step? where isCurrent: move(to: step)
            case nil where isCurrent: finish(.completed)
            case .some, nil: ()
            }
        }.onDisappear { run.cancel() }
    }

    private func progress(at current: Int, layout: StepProgressLayout) -> some View {
        StepProgress(
            steps, layout: layout,
            status: { step in
                switch steps.index(id: step.id) ?? steps.endIndex {
                case ..<current: .complete
                case current: run.execution.is(\.failed) ? .error : .current
                default: .upcoming
                }
            }
        ) { step in Text(step.title).lineLimit(1) }.padding(.horizontal, theme.spacing.contentPadding).padding(.top, theme.spacing.contentPadding).padding(.bottom, theme.spacing.md)
    }

    private func actions(for step: GuidedStep<ID>?, previous: GuidedStep<ID>?, next: GuidedStep<ID>?) -> some View {
        let label: LocalizedStringResource = next == nil ? finishLabel ?? .apply : .next
        let skipped = step?.isOptional == true ? next : nil
        let failure = run.execution[case: \.failed]?.localizedDescription

        return VStack(alignment: .leading, spacing: theme.spacing.item) {
            failure.map { reason in NoticeBanner(Notice(LocalizedStringResource.thisStepCouldNotFinish, message: "\(reason)", severity: .failure), onDismiss: restart) }
            HStack(spacing: theme.spacing.sm) {
                Button(.cancel, role: .cancel) { finish(.dismissed) }.keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
                previous.map { step in Button(.back) { move(to: step) }.disabled(run.isRunning) }
                skipped.map { step in Button(.skip) { move(to: step) }.disabled(run.isRunning) }
                step.map { step in
                    AsyncActionButton(label, run: run, cancelsOnDisappear: true, onFailure: { _ in }) { (progress: ProgressManager) async throws(any Error) in
                        try await onAdvance(step)
                        try Task.checkCancellation()
                        accepted = run.progress === progress && currentStepID == step.id && answer == nil ? ObjectIdentifier(progress) : accepted
                    }.disabled(!step.canAdvance || currentStepID != step.id).keyboardShortcut(.defaultAction)
                }
            }
        }.disabled(answer != nil).padding(.horizontal, theme.spacing.contentPadding).padding(.top, theme.spacing.md).padding(.bottom, theme.spacing.contentPadding)
    }

    private func move(to step: GuidedStep<ID>) { withAnimation(theme.motion.animation(.snappy, policy: motionPolicy)) { currentStepID = step.id } }

    private func restart() {
        run.cancel()
        (run, accepted) = (ActionRun(), nil)
    }

    private func finish(_ outcome: GuidedFlowOutcome) {
        switch answer {
        case nil:
            answer = outcome
            run.cancel()
            onFinish(outcome)
        case .some: ()
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var guidedStepHeading: Typography.Role = .title2
    @Entry public var guidedStepSubtitle: Typography.Role = .callout
}
