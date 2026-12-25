public import Foundation
internal import IdentifiedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GuidedFlowOutcome: Sendable {
    case completed
    case dismissed
}

public struct GuidedStep<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public let id: ID
    public let title: LocalizedStringResource
    public let subtitle: LocalizedStringResource?
    public let systemImage: String?
    public let canAdvance: Bool
    public let isOptional: Bool

    public init(id: ID, title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, systemImage: String? = nil, canAdvance: Bool = true, isOptional: Bool = false) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.canAdvance = canAdvance
        self.isOptional = isOptional
    }
}

public struct GuidedFlow<ID: Hashable & Sendable, StepContent: View>: View {
    private let steps: IdentifiedArrayOf<GuidedStep<ID>>
    @Binding private var currentStepID: ID
    private let finishLabel: LocalizedStringResource?
    private let onAdvance: @MainActor (GuidedStep<ID>) async throws -> Void
    private let onFinish: @MainActor (GuidedFlowOutcome) -> Void
    private let stepContent: (GuidedStep<ID>) -> StepContent

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var finished: ID?
    @State private var isAdvancing = false
    @State private var failure: String?
    @AccessibilityFocusState private var isTitleFocused: Bool

    public init(
        steps: [GuidedStep<ID>], currentStepID: Binding<ID>, finishLabel: LocalizedStringResource? = nil, onAdvance: @escaping @MainActor (GuidedStep<ID>) async throws -> Void = { _ in },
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
                            Text(step.title).font(theme.typography.title2).foregroundStyle(theme.colors.primary).accessibilityAddTraits(.isHeader).accessibilityFocused($isTitleFocused)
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
        }.fittedScrollHeight().onChange(of: steps[id: currentStepID] == nil ? active?.id : nil, initial: true) { _, resolved in
            switch resolved {
            case let id?: currentStepID = id
            case nil: break
            }
        }.onChange(of: active?.id) {
            failure = nil
            isTitleFocused = true
        }.onChange(of: finished) { _, id in
            switch (id.flatMap { steps[id: $0] }, id.flatMap(steps.element(after:))) {
            case (_, let next?): move(to: next)
            case (.some, nil): onFinish(.completed)
            case (nil, nil): break
            }
            finished = nil
        }
    }

    private func progress(at current: Int) -> some View {
        StepProgress(
            steps, layout: .horizontal,
            status: { step in
                switch steps.index(id: step.id) ?? steps.endIndex {
                case ..<current: .complete
                case current: .current
                default: .upcoming
                }
            }
        ) { step in Text(step.title).lineLimit(1) }.padding(.horizontal, theme.spacing.contentPadding).padding(.top, theme.spacing.contentPadding).padding(.bottom, theme.spacing.md)
    }

    private func actions(for step: GuidedStep<ID>?, previous: GuidedStep<ID>?, next: GuidedStep<ID>?) -> some View {
        let label: LocalizedStringResource = next == nil ? finishLabel ?? .apply : .next
        let skipped = step?.isOptional == true ? next : nil

        return VStack(alignment: .leading, spacing: theme.spacing.item) {
            failure.map { reason in NoticeBanner(Notice(LocalizedStringResource("This Step Could Not Finish", bundle: .module), message: "\(reason)", severity: .failure)) { failure = nil } }
            HStack(spacing: theme.spacing.sm) {
                Button(.cancel, role: .cancel) { onFinish(.dismissed) }.keyboardShortcut(.cancelAction)
                Spacer(minLength: 0)
                previous.map { step in Button(.back) { move(to: step) }.disabled(isAdvancing) }
                skipped.map { step in Button(.skip) { move(to: step) }.disabled(isAdvancing) }
                step.map { step in
                    AsyncActionButton(label, cancelsOnDisappear: true, onFailure: { error in failure = error.localizedDescription }) { () async throws(any Error) in
                        failure = nil
                        isAdvancing = true
                        defer { isAdvancing = false }
                        try await onAdvance(step)
                        finished = step.id
                    }.buttonStyle(.borderedProminent).disabled(!step.canAdvance).keyboardShortcut(.defaultAction)
                }
            }
        }.padding(.horizontal, theme.spacing.contentPadding).padding(.top, theme.spacing.md).padding(.bottom, theme.spacing.contentPadding)
    }

    private func move(to step: GuidedStep<ID>) { withAnimation(theme.motion.animation(.snappy, policy: motionPolicy)) { currentStepID = step.id } }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension IdentifiedArray { func element(after id: ID) -> Element? { index(id: id).flatMap { index in self[index...].dropFirst().first } } }
