internal import Appearance
public import Foundation
internal import IdentifiedCollections
internal import Interaction
internal import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum GuidedFlowOutcome: Sendable {
    case completed
    case dismissed
}

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct GuidedFlow<ID: Hashable & Sendable, StepContent: View>: View {
    private let steps: IdentifiedArrayOf<GuidedStep<ID>>
    @Binding private var currentStepID: ID
    private let finishLabel: LocalizedStringResource?
    private let onFinish: @MainActor (GuidedFlowOutcome) -> Void
    private let stepContent: (GuidedStep<ID>) -> StepContent

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy

    public init(
        steps: [GuidedStep<ID>], currentStepID: Binding<ID>, finishLabel: LocalizedStringResource? = nil, onFinish: @escaping @MainActor (GuidedFlowOutcome) -> Void,
        @ContentBuilder content: @escaping (GuidedStep<ID>) -> StepContent
    ) {
        self.steps = IdentifiedArray(steps, uniquingIDsWith: { first, _ in first })
        _currentStepID = currentStepID
        self.finishLabel = finishLabel
        self.onFinish = onFinish
        self.stepContent = content
    }

    public var body: some View {
        let index = steps.index(id: currentStepID) ?? steps.startIndex
        let active = steps[index...].first
        let next = steps[index...].dropFirst().first
        let skipped = active?.isOptional == true ? next : nil
        let (advanceLabel, advance): (LocalizedStringResource, @MainActor () -> Void) =
            switch next {
            case let step?: (.next, { move(to: step) })
            case nil: (finishLabel ?? .apply, { onFinish(.completed) })
            }

        ScrollHost(style: ScrollViewportStyle(scrollerChrome: .overlayNoSlot, elasticity: .clamped, sizing: .fitted(), edgeFadeStyle: .soft, floatingAccessories: [.topHeader, .bottomFooter])) {
            active.map { step in
                VStack(alignment: .leading, spacing: theme.spacing.md) {
                    HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
                        step.systemImage.map { name in Image(systemName: name).font(theme.typography.title2).foregroundStyle(theme.colors.accent).accessibilityHidden(true) }
                        VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                            Text(step.title).font(theme.typography.title2).foregroundStyle(theme.colors.primary)
                            step.subtitle.map { subtitle in Text(subtitle).font(theme.typography.callout).foregroundStyle(theme.colors.secondary) }
                        }.firstTextMidlineGuide(role: .title2)
                    }
                    stepContent(step).frame(maxWidth: .infinity, alignment: .leading)
                }.id(step.id).transition(.opacity)
            }.frame(maxWidth: .infinity, alignment: .leading).motionAnimation(theme.motion.animation(for: .snappy), value: active?.id)
        } header: {
            steps.count > 1
                ? StepProgress(
                    steps, layout: .horizontal,
                    status: { step in
                        switch steps.index(id: step.id) ?? steps.endIndex {
                        case ..<index: .complete
                        case index: .current
                        default: .upcoming
                        }
                    }
                ) { step in Text(step.title).lineLimit(1) }.padding(.bottom, theme.spacing.md + theme.spacing.xs) : nil
        } footer: {
            HStack(spacing: theme.spacing.sm) {
                Button(.cancel, role: .cancel) { onFinish(.dismissed) }
                Spacer(minLength: 0)
                steps[..<index].last.map { step in Button(.back) { move(to: step) } }
                skipped.map { step in Button(.skip) { move(to: step) } }
                Button(advanceLabel, action: advance).buttonStyle(.borderedProminent).disabled(active?.canAdvance != true).keyboardShortcut(.defaultAction)
            }.padding(.top, theme.spacing.md)
        }.padding(theme.spacing.contentPadding).onChange(of: steps[id: currentStepID] == nil ? active?.id : nil, initial: true) { _, resolved in resolved.map { id in currentStepID = id } }
    }

    private func move(to step: GuidedStep<ID>) { withAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy)) { currentStepID = step.id } }
}
