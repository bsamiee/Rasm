internal import Appearance
public import CasePaths
public import Foundation
internal import Interaction
internal import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable
public enum GuidedFlowOutcome: Equatable, Hashable, Sendable {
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

    public init(
        id: ID,
        title: LocalizedStringResource,
        subtitle: LocalizedStringResource? = nil,
        systemImage: String? = nil,
        canAdvance: Bool = true,
        isOptional: Bool = false,
    ) {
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
    private let steps: [GuidedStep<ID>]
    @Binding private var currentStepID: ID
    private let finishLabel: LocalizedStringResource
    private let onFinish: @MainActor (GuidedFlowOutcome) -> Void
    private let stepContent: (GuidedStep<ID>) -> StepContent

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy

    public init(
        steps: [GuidedStep<ID>],
        currentStepID: Binding<ID>,
        finishLabel: LocalizedStringResource? = nil,
        onFinish: @escaping @MainActor (GuidedFlowOutcome) -> Void,
        @ContentBuilder content: @escaping (GuidedStep<ID>) -> StepContent,
    ) {
        self.steps = steps
        _currentStepID = currentStepID
        self.finishLabel = finishLabel ?? LocalizedStringResource("Apply", bundle: .module)
        self.onFinish = onFinish
        self.stepContent = content
    }

    public var body: some View {
        let indexByID = Dictionary(steps.enumerated().map { offset, step in (step.id, offset) }, uniquingKeysWith: { first, _ in first })
        let activeIndex = indexByID[currentStepID] ?? 0
        let activeStep = steps.indices.contains(activeIndex) ? steps[activeIndex] : nil
        let isFirst = activeIndex == 0
        let isLast = activeIndex >= max(0, steps.count - 1)

        let style = ScrollViewportStyle(
            scrollerChrome: .overlayNoSlot,
            elasticity: .clamped,
            sizing: .fitted(),
            edgeFadeStyle: .soft,
            floatingAccessories: steps.count > 1 ? [.topHeader, .bottomFooter] : [.bottomFooter],
        )

        ScrollHost(style: style) {
            Group {
                if let activeStep {
                    VStack(alignment: .leading, spacing: theme.spacing.md) {
                        stepHeader(activeStep)
                        stepContent(activeStep)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .id(activeStep.id)
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .motionAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy), value: activeStep?.id)
        } header: {
            if steps.count > 1 {
                StepProgress(
                    steps,
                    layout: .horizontal,
                    status: { step in
                        switch indexByID[step.id] {
                            case let index? where index < activeIndex: .complete
                            case activeIndex: .current
                            default: .upcoming
                        }
                    },
                ) { step in
                    Text(step.title)
                        .lineLimit(1)
                }
                .padding(.bottom, theme.spacing.md + theme.spacing.xs)
            }
        } footer: {
            HStack(spacing: theme.spacing.sm) {
                Button(LocalizedStringResource("Cancel", bundle: .module), role: .cancel) {
                    onFinish(.dismissed)
                }

                Spacer(minLength: 0)

                if !isFirst {
                    Button {
                        move(to: activeIndex - 1)
                    } label: {
                        Text("Back", bundle: .module)
                    }
                }

                if let activeStep, activeStep.isOptional, !isLast {
                    Button {
                        move(to: activeIndex + 1)
                    } label: {
                        Text("Skip", bundle: .module)
                    }
                }

                Button {
                    if isLast {
                        onFinish(.completed)
                    } else {
                        move(to: activeIndex + 1)
                    }
                } label: {
                    Text(isLast ? finishLabel : LocalizedStringResource("Next", bundle: .module))
                }
                .buttonStyle(.borderedProminent)
                .disabled(!(activeStep?.canAdvance ?? false))
                .keyboardShortcut(.defaultAction)
            }
            .padding(.top, theme.spacing.md)
        }
        .padding(theme.spacing.contentPadding)
        .onChange(of: [Optional(currentStepID), activeStep?.id], initial: true) {
            if let activeStep, currentStepID != activeStep.id { currentStepID = activeStep.id }
        }
    }

    private func stepHeader(_ step: GuidedStep<ID>) -> some View {
        HStack(alignment: .firstTextMidline, spacing: theme.spacing.sm) {
            if let systemImage = step.systemImage {
                Image(systemName: systemImage)
                    .font(theme.typography.title2)
                    .foregroundStyle(theme.colors.accent)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                Text(step.title)
                    .font(theme.typography.title2)
                    .foregroundStyle(theme.colors.primary)
                if let subtitle = step.subtitle {
                    Text(subtitle)
                        .font(theme.typography.callout)
                        .foregroundStyle(theme.colors.secondary)
                }
            }
            .firstTextMidlineGuide(role: .title2)
        }
    }

    private func move(to index: Int) {
        guard steps.indices.contains(index) else { return }
        let animation = theme.motion.animation(for: .snappy, policy: motionPolicy)
        withAnimation(animation) {
            currentStepID = steps[index].id
        }
    }
}
