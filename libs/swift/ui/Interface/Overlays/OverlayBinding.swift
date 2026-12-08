import AppKit
import Foundation
import Observation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

@MainActor @Observable private final class BoundOverlayContent<Card: View> {
    @ObservationIgnored var wasWithdrawn = false
    var render: @MainActor () -> Card

    init(render: @escaping @MainActor () -> Card) {
        self.render = render
    }
}

// --- [SERVICES] --------------------------------------------------------------------------

@MainActor private final class OverlayBindingSource<Item: Identifiable, Card: View> {
    // --- [STORAGE]

    private final class Incarnation {
        weak var controller: OverlayController?
        let itemID: Item.ID?
        let continuity: UUID
        var disablesAnimations: Bool?
        var isRetired = false

        init(controller: OverlayController?, itemID: Item.ID?, continuity: UUID) {
            self.controller = controller
            self.itemID = itemID
            self.continuity = continuity
        }
    }

    private final class Update {
        let incarnation: Incarnation
        let binding: Binding<Item?>
        let configuration: OverlayConfiguration
        let build: @MainActor (Item) -> Card

        init(incarnation: Incarnation, binding: Binding<Item?>, configuration: OverlayConfiguration, build: @escaping @MainActor (Item) -> Card) {
            self.incarnation = incarnation
            self.binding = binding
            self.configuration = configuration
            self.build = build
        }
    }

    private struct Presentation {
        let incarnation: Incarnation
        let handle: OverlayHandle
        let content: BoundOverlayContent<Card>
        let completion: Task<Void, Never>

        @MainActor var isReplaceable: Bool {
            let state = handle.state
            return state == .queued || state.isLive
        }
    }

    private enum Sample {
        case current(Item?)
        case superseded
        case withdrawn
    }

    private var isAppeared = false
    private var latest: Update?
    private var presentations: [Presentation] = []
    private var update: Task<Void, Never>?
    private var isSampling = false
    private var canResample = true

    // --- [LIFETIME]

    nonisolated init() {}

    func appear() {
        isAppeared = true
        scheduleReconciliation()
    }

    func disappear() {
        isAppeared = false
    }

    isolated deinit {
        update?.cancel()
        let prior = takePresentations()
        guard !prior.isEmpty else { return }
        Task { @MainActor in
            Self.dismiss(prior, disablesAnimations: true)
        }
    }

    private func takePresentations() -> [Presentation] {
        let prior = presentations
        presentations.removeAll()
        for presentation in prior { presentation.completion.cancel() }
        return prior
    }

    private static func dismiss(_ presentations: [Presentation], disablesAnimations: Bool) {
        for presentation in presentations.reversed() {
            presentation.incarnation.controller?.dismiss(presentation.handle, disablesAnimations: disablesAnimations)
        }
    }

    // --- [RECONCILIATION]

    func stage(
        itemID: Item.ID?,
        binding: Binding<Item?>,
        controller: OverlayController?,
        configuration: OverlayConfiguration,
        disablesAnimations: Bool?,
        build: @escaping @MainActor (Item) -> Card,
    ) {
        let prior = latest?.incarnation
        let sameDestination = prior?.controller === controller
        let continuity = sameDestination && prior?.itemID != nil && itemID != nil ? prior?.continuity : nil
        let incarnation =
            if let prior, sameDestination, prior.itemID == itemID, !prior.isRetired {
                prior
            } else {
                Incarnation(controller: controller, itemID: itemID, continuity: continuity ?? UUID())
            }
        if incarnation.disablesAnimations == nil { incarnation.disablesAnimations = disablesAnimations }
        latest = Update(incarnation: incarnation, binding: binding, configuration: configuration, build: build)
        if !isSampling { scheduleReconciliation() }
    }

    private func scheduleReconciliation(resampling: Bool = false) {
        guard update == nil else { return }
        update = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            update = nil
            canResample = !resampling
            defer { canResample = true }
            reconcile()
        }
    }

    private func sample(_ snapshot: Update) -> Sample {
        let incarnation = snapshot.incarnation
        guard !incarnation.isRetired else { return .withdrawn }
        guard !isSampling else {
            if canResample { scheduleReconciliation(resampling: true) }
            return .superseded
        }
        isSampling = true
        let item = snapshot.binding.wrappedValue
        let matches = item?.id == incarnation.itemID
        isSampling = false
        guard latest === snapshot else {
            if canResample { scheduleReconciliation(resampling: true) }
            return .superseded
        }
        guard matches else {
            incarnation.isRetired = true
            if item == nil {
                latest = nil
                Self.dismiss(takePresentations(), disablesAnimations: false)
            }
            return .withdrawn
        }
        return .current(item)
    }

    private func reconcile() {
        guard let latest else { return }
        let sampled = sample(latest)
        if case .superseded = sampled { return }
        let prior = presentations
        defer {
            for presentation in prior {
                presentation.incarnation.controller?.sourceDidChange(for: presentation.handle)
            }
        }
        guard case .current(let item) = sampled else { return }
        let incarnation = latest.incarnation
        let disablesAnimations = incarnation.disablesAnimations ?? false
        incarnation.disablesAnimations = disablesAnimations
        guard let controller = incarnation.controller, let item else {
            Self.dismiss(takePresentations(), disablesAnimations: disablesAnimations)
            return
        }
        if let matching = presentations.last, matching.incarnation === incarnation, !matching.content.wasWithdrawn {
            if case .finished(let end) = matching.handle.state, end != .ownerReleased {
                clear(latest)
            } else {
                matching.content.render = { [build = latest.build] in build(item) }
            }
            return
        }
        if let previous = presentations.last, previous.incarnation.continuity != incarnation.continuity || !isAppeared {
            Self.dismiss(takePresentations(), disablesAnimations: disablesAnimations)
        }
        guard isAppeared, self.latest === latest else { return }
        submit(item, update: latest, to: controller, disablesAnimations: disablesAnimations)
    }

    private func submit(_ item: Item, update: Update, to controller: OverlayController, disablesAnimations: Bool) {
        let incarnation = update.incarnation
        let content = BoundOverlayContent { [build = update.build] in build(item) }
        let previous = presentations.last(where: \.isReplaceable)?.handle
        let handle = controller.present(
            update.configuration,
            replacement: previous.map(OverlayController.Replacement.preferred),
            refreshSource: { [weak self] installation in
                if !content.wasWithdrawn, let self, let snapshot = refreshUpdate(for: incarnation, installation: installation) {
                    switch sample(snapshot) {
                        case .current(let item?):
                            if snapshot.incarnation === incarnation { content.render = { [build = snapshot.build] in build(item) } }
                            return .current(disablesAnimations: disablesAnimations)
                        case .superseded where refreshUpdate(for: incarnation, installation: installation) != nil:
                            return .deferred
                        case .current(nil), .superseded, .withdrawn: break
                    }
                }
                content.wasWithdrawn = true
                return .withdrawn
            },
            content: { BoundOverlayCard(content: content) },
        )
        guard !content.wasWithdrawn else { return }
        presentations.removeAll { presentation in
            guard case .finished = presentation.handle.state else { return false }
            presentation.completion.cancel()
            return true
        }
        let completion = Task { @MainActor [weak self] in
            guard let end = try? await handle.waitUntilFinished() else { return }
            self?.finish(handle, end: end)
        }
        presentations.append(Presentation(incarnation: incarnation, handle: handle, content: content, completion: completion))
    }

    private func refreshUpdate(for incarnation: Incarnation, installation: OverlayEntry.Installation) -> Update? {
        guard !incarnation.isRetired, let latest, !latest.incarnation.isRetired else { return nil }
        if latest.incarnation === incarnation { return latest }
        guard installation == .detached, latest.incarnation.continuity == incarnation.continuity,
            latest.incarnation.itemID != incarnation.itemID
        else { return nil }
        return latest
    }

    private func finish(_ handle: OverlayHandle, end: OverlayHandle.End) {
        guard let presentation = presentations.first(where: { presentation in presentation.handle === handle }) else { return }
        if end != .ownerReleased, !presentation.content.wasWithdrawn, let latest,
            latest.incarnation === presentation.incarnation, presentation.incarnation.controller != nil
        {
            switch sample(latest) {
                case .current(.some): clear(latest)
                case .superseded: return
                case .current(nil), .withdrawn: break
            }
        }
        presentations.removeAll { presentation in presentation.handle === handle }
    }

    private func clear(_ latest: Update) {
        self.latest = nil
        let prior = takePresentations()
        latest.binding.wrappedValue = nil
        Self.dismiss(prior, disablesAnimations: false)
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

private struct BoundOverlayCard<Card: View>: View {
    let content: BoundOverlayContent<Card>

    var body: some View { content.render() }
}

private struct OverlayBindingModifier<Item: Identifiable, Card: View>: ViewModifier {
    // --- [MODIFIER]

    @Environment(OverlayController.self) private var scopedController: OverlayController?
    @State private var source = OverlayBindingSource<Item, Card>()
    @Binding var item: Item?
    let controller: OverlayController?
    let configuration: OverlayConfiguration
    let build: @MainActor (Item) -> Card

    func body(content: Content) -> some View {
        let reader = Reader(
            source: source,
            itemID: item?.id,
            binding: $item,
            controller: controller ?? scopedController,
            configuration: configuration,
            build: build,
        )
        return content.background {
            reader
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onAppear {
            source.appear()
            reader.stage(itemID: reader.binding.wrappedValue?.id, disablesAnimations: nil)
        }
        .onDisappear(perform: source.disappear)
    }

    // --- [TRANSACTION]

    private struct Reader: NSViewRepresentable {
        let source: OverlayBindingSource<Item, Card>
        let itemID: Item.ID?
        let binding: Binding<Item?>
        let controller: OverlayController?
        let configuration: OverlayConfiguration
        let build: @MainActor (Item) -> Card

        func makeNSView(context: Context) -> NSView {
            stage(itemID: itemID, disablesAnimations: context.transaction.disablesAnimations)
            return NSView()
        }

        func updateNSView(_: NSView, context: Context) {
            stage(itemID: itemID, disablesAnimations: context.transaction.disablesAnimations)
        }

        func stage(itemID: Item.ID?, disablesAnimations: Bool?) {
            source.stage(
                itemID: itemID,
                binding: binding,
                controller: controller,
                configuration: configuration,
                disablesAnimations: disablesAnimations,
                build: build,
            )
        }
    }
}

extension View {
    @MainActor
    public func overlayPresentation<Item: Identifiable, Card: View>(
        item: Binding<Item?>,
        in controller: OverlayController? = nil,
        configuration: OverlayConfiguration = .init(),
        @ContentBuilder content: @escaping @MainActor (Item) -> Card,
    ) -> some View {
        modifier(OverlayBindingModifier(item: item, controller: controller, configuration: configuration, build: content))
    }
}
