public import Foundation
public import Interface
internal import Privacy
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct PermissionSetup<Summary: View>: View {
    private enum Step: Hashable, Sendable {
        case features
        case feature(PermissionFeature.ID)
        case summary
    }

    private let monitor: PermissionMonitor
    private let title: LocalizedStringResource
    private let progressLayout: StepProgressLayout?
    private let onFinish: @MainActor (GuidedFlowOutcome) -> Void
    private let summary: Summary

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @State private var revisited: Step?

    public init(
        _ monitor: PermissionMonitor, title: LocalizedStringResource? = nil, progressLayout: StepProgressLayout? = .vertical(), onFinish: @escaping @MainActor (GuidedFlowOutcome) -> Void,
        @ContentBuilder summary: () -> Summary = { EmptyView() }
    ) {
        (self.monitor, self.title, self.progressLayout, self.onFinish) = (monitor, title ?? .setupSummary, progressLayout, onFinish)
        self.summary = summary()
    }

    public var body: some View {
        let selected = monitor.chosen
        let pending = selected.first { feature in !monitor.isReady(feature) }
        let resumed: Step = monitor.progress.hasChosen ? pending.map { .feature($0.id) } ?? .summary : .features
        let steps = [GuidedStep(id: Step.features, title: .chooseFeatures)] + selected.map(step) + [GuidedStep(id: Step.summary, title: title)]
        let order = steps.map(\.id)
        let current = revisited.flatMap { order.contains($0) ? $0 : nil } ?? resumed
        let selection = Binding(get: { current }, set: { next in move(from: current, to: next, in: order) })
        switch monitor.progressFailure {
        case .read:
            ContentUnavailableView {
                Text("Saved setup choices could not be read.", bundle: .module)
            } description: {
                Text("Start again to replace the saved choices. This leaves your macOS permissions unchanged.", bundle: .module)
            } actions: {
                Button(action: monitor.restartSetup) { Text("Start Again", bundle: .module) }
            }
        case .write:
            LabeledContent {
                Button {
                    monitor.saveProgress()
                } label: {
                    Text("Try Again", bundle: .module)
                }
            } label: {
                Text("Your choices could not be saved.", bundle: .module)
            }
        case nil:
            GuidedFlow(steps: steps, currentStepID: selection, finishLabel: .done, progressLayout: progressLayout, onFinish: finish) { step in
                VStack(alignment: .leading, spacing: theme.spacing.md) {
                    switch step.id {
                    case .features:
                        ForEach(monitor.features) { feature in
                            Toggle(isOn: Binding(get: { monitor.isChosen(feature) && !monitor.isDeferred(feature) }, set: { monitor.select(feature, enabled: $0) })) { label(feature) }
                        }
                    case .feature(let id): selected.first { $0.id == id }.map { feature in PermissionList(monitor, items: feature.items) }
                    case .summary:
                        ForEach(monitor.features) { feature in
                            LabeledContent {
                                Text(summary(for: feature))
                            } label: {
                                label(feature)
                            }
                        }
                        PermissionList(monitor, items: monitor.steps)
                        summary
                    }
                }
            }.task(id: monitor.items.map(\.id)) { await monitor.follow(Set(monitor.items.map(\.permission))) }.onChange(of: selected.filter(monitor.isReady).map(\.id)) { previous, ready in
                revisited = ready.contains { id in !previous.contains(id) && current == .feature(id) } ? nil : revisited
            }
        }
    }

    private func step(_ feature: PermissionFeature) -> GuidedStep<Step> {
        let ready = monitor.isReady(feature)
        return GuidedStep(id: .feature(feature.id), title: feature.title, subtitle: feature.reason, icon: feature.symbol, canAdvance: ready, isOptional: !ready)
    }

    private func move(from current: Step, to next: Step, in order: [Step]) {
        let direction = (order.firstIndex(of: next) ?? order.startIndex) - (order.firstIndex(of: current) ?? order.startIndex)
        let transition: (step: Step?, advance: (@MainActor () -> Void)?) =
            switch (direction, current) {
            case (..<0, _): (next, nil)
            case (0, _): (revisited, nil)
            case (_, .features): (nil, { monitor.progress.hasChosen = true })
            case (_, .feature(let id)) where monitor.chosen.contains(where: { $0.id == id && !monitor.isReady($0) }): (nil, { monitor.deferFeature(id) })
            case (_, .feature), (_, .summary): (nil, nil)
            }
        revisited = transition.step
        transition.advance?()
    }

    private func finish(_ outcome: GuidedFlowOutcome) {
        switch outcome {
        case .dismissed: onFinish(.dismissed)
        case .completed: monitor.finishSetup { [onFinish] in onFinish(.completed) }
        }
    }

    private func summary(for feature: PermissionFeature) -> LocalizedStringResource {
        switch (monitor.isChosen(feature), monitor.isDeferred(feature), monitor.isReady(feature)) {
        case (false, _, _), (_, true, _): .init("Skipped", bundle: .module)
        case (_, _, true) where feature.items.contains(where: { monitor[$0.permission] == .indeterminate }): .init("Waiting for a device", bundle: .module)
        case (_, _, true): .allowed
        case (_, _, false) where feature.items.contains(where: { monitor[$0.permission] == .awaitingApproval }): .waitingForApproval
        case (_, _, false): .init("Needs attention", bundle: .module)
        }
    }

    private func label(_ feature: PermissionFeature) -> some View {
        let missing = feature.items.filter { item in monitor[item.permission]?.canAdvanceSetup != true }.map { item in item.name.resolved(in: locale) }
        return Label {
            VStack(alignment: .leading, spacing: theme.spacing.xs) {
                Text(feature.title).foregroundStyle(theme.colors.primary)
                feature.reason.map { reason in Text(reason) }
                if !missing.isEmpty { Text("Needs \(missing, format: .list(type: .and))", bundle: .module) }
            }.foregroundStyle(theme.colors.secondary).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Glyph(feature.symbol).foregroundStyle(theme.colors.secondary)
        }
    }
}
