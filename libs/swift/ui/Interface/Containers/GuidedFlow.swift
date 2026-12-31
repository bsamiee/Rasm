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
    private let onAdvance: @MainActor (GuidedStep<ID>) async throws(any Error) -> Void
    private let onFinish: @MainActor (GuidedFlowOutcome) -> Void
    private let stepContent: (GuidedStep<ID>) -> StepContent

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy

    @State private var run = ActionRun()
    @State private var accepted: ObjectIdentifier?
    @State private var answer: GuidedFlowOutcome?

    @AccessibilityFocusState private var isTitleFocused: Bool

    public init(
        steps: [GuidedStep<ID>], currentStepID: Binding<ID>, finishLabel: LocalizedStringResource? = nil, onAdvance: @escaping @MainActor (GuidedStep<ID>) async throws(any Error) -> Void = { _ in },
        onFinish: @escaping @MainActor (GuidedFlowOutcome) -> Void, @ContentBuilder content: @escaping (GuidedStep<ID>) -> StepContent
    ) {
        self.steps = IdentifiedArray(steps, uniquingIDsWith: { first, _ in first })
        _currentStepID = currentStepID
        self.finishLabel = finishLabel
        self.onAdvance = onAdvance
        self.onFinish = onFinish
        self.stepContent = content
    }

    public var body: some View {
        let index = steps.index(id: currentStepID) ?? steps.startIndex
        let active = steps[index...].first
        let next = steps[index...].dropFirst().first
        let showsHeader = steps.count > 1

        let scroll = ScrollView(.vertical) {
            active.map { step in
                VStack(alignment: .leading, spacing: theme.spacing.md) {
                    HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
                        step.systemImage.map { name in Image(systemName: name).font(theme.typography.title2).foregroundStyle(theme.colors.accent).accessibilityHidden(true) }
                        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                            Text(step.title).textRole(.title2).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader).accessibilityFocused($isTitleFocused)
                            step.subtitle.map { subtitle in Text(subtitle).font(theme.typography.callout).foregroundStyle(theme.colors.secondary) }
                        }.firstTextMidlineGuide(role: .title2)
                    }
                    stepContent(step).frame(maxWidth: .infinity, alignment: .leading)
                }.id(step.id).transition(.opacity)
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, theme.spacing.contentPadding).padding(.top, showsHeader ? theme.spacing.xs : theme.spacing.contentPadding).padding(
                .bottom, theme.spacing.xs
            ).motionAnimation(.snappy, value: active?.id)
        }.scrollBounceBehavior(.basedOnSize).scrollEdgeEffectStyle(.soft, for: .all).concentricScrollIndicators(edges: showsHeader ? [] : .top)

        scroll.safeAreaBar(edge: .top, spacing: 0) { showsHeader ? progress(at: index) : nil }.safeAreaBar(edge: .bottom, spacing: 0) {
            actions(for: active, previous: steps[..<index].last, next: next)
        }.fittedScrollHeight().onChange(of: [currentStepID, active?.id], initial: true) { previous, shown in
            currentStepID = active?.id ?? currentStepID
            isTitleFocused = previous.last != shown.last
            restart()
        }.onChange(of: accepted) { _, attempt in
            let isCurrent = attempt == ObjectIdentifier(run)
            accepted = nil
            switch next {
            case let step? where isCurrent: move(to: step)
            case nil where isCurrent: finish(.completed)
            case .some, nil: ()
            }
        }.onDisappear { run.cancel() }
    }

    private func progress(at current: Int) -> some View {
        StepProgress(
            steps, layout: .horizontal,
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
                    AsyncActionButton(label, run: run, cancelsOnDisappear: true, onFailure: { _ in }) { () async throws(any Error) in
                        let attempt = ObjectIdentifier(run)
                        try await onAdvance(step)
                        accepted = attempt
                    }.buttonStyle(.borderedProminent).disabled(!step.canAdvance).keyboardShortcut(.defaultAction)
                }
            }
        }.padding(.horizontal, theme.spacing.contentPadding).padding(.top, theme.spacing.md).padding(.bottom, theme.spacing.contentPadding)
    }

    private func move(to step: GuidedStep<ID>) { withAnimation(theme.motion.animation(.snappy, policy: motionPolicy)) { currentStepID = step.id } }

    private func restart() {
        run.cancel()
        (run, answer) = (ActionRun(), nil)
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
