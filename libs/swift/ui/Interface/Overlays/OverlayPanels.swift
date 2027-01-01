internal import Algorithms
internal import AppKit
internal import Observation
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class OverlayPanels {
    @MainActor @Observable final class Mount {
        let id: Overlay.Presentation.ID
        weak var controller: OverlayController?
        var cards: [OverlayController.Card]

        init(_ id: Overlay.Presentation.ID, controller: OverlayController?, cards: [OverlayController.Card]) { (self.id, self.controller, self.cards) = (id, controller, cards) }
    }

    private struct Member {
        let mount: Mount
        let panel: SurfacePanel<OverlayPanelContent>
        let placement: Overlay.Placement
        let lane: Overlay.Lane.ID
        let step: Int
    }

    private var members: [Overlay.Presentation.ID: Member] = [:]
    private let makeController: @MainActor () -> OverlayController

    init(_ makeController: @escaping @MainActor () -> OverlayController) { self.makeController = makeController }

    // --- [READING]

    func panel(_ id: Overlay.Presentation.ID) -> SurfacePanel<OverlayPanelContent>? { members[id].flatMap { $0.panel.isPresented ? $0.panel : nil } }
    func owns(_ target: NSWindow) -> Bool { members.values.contains { member in member.panel.panelWindow.map { $0.owns(target) || member.panel.overlays.owns(target, from: $0) } == true } }
    // --- [PRESENTING]

    func draw(_ cards: [Overlay.Presentation.ID?: [OverlayController.Card]]) { members.forEach { id, member in member.mount.cards = cards[id] ?? [] } }

    func update(_ entries: some Sequence<OverlaySchedule.Entry>, cards: [Overlay.Presentation.ID?: [OverlayController.Card]], in controller: OverlayController) {
        let groups = OrderedDictionary(grouping: entries, by: \.panel)
        members.keys.filter { groups[$0] == nil }.forEach(close)
        groups.forEach { id, entries in
            switch (members[id], entries.first(where: \.isLive), entries[0]) {
            case (nil, let live?, _): open(id, for: live, cards: cards[id] ?? [], in: controller)
            case (nil, nil, _): controller.send(entries.map { .removed($0.id) })
            case (let member?, nil, let entry) where entry.sharedPanel == nil: member.panel.dismiss(reason: entry.dismissReason, animated: entry.isAnimated)
            case (.some, _, _): ()
            }
        }
    }

    func closeAll() { members.keys.forEach(close) }

    private func close(_ id: Overlay.Presentation.ID) {
        let member = members.removeValue(forKey: id)
        member?.mount.controller = nil
        let panel = member?.panel
        panel?.onDismiss = nil
        panel?.overlays.invalidate()
        panel?.dismiss(animated: false)
    }

    private func open(_ id: Overlay.Presentation.ID, for entry: OverlaySchedule.Entry, cards: [OverlayController.Card], in controller: OverlayController) {
        switch entry.overlay.placement {
        case .panel(let base, let placement, let size):
            let lane = controller[entry.overlay.lane]
            let isShared = entry.sharedPanel != nil
            let step = isShared ? 0 : firstFreeStep(at: entry.overlay.placement, in: lane)
            let mount = Mount(id, controller: controller, cards: cards)
            let panel = makePanel(mount, for: entry, from: base, sharing: isShared ? placement.edge : nil)
            members[id] = Member(mount: mount, panel: panel, placement: entry.overlay.placement, lane: lane.id, step: step)
            let isShown = panel.show(at: placement, size: size, referenceScreen: controller.hostWindow?.screen, cascade: CGFloat(step) * lane.cascade)
            switch members[id] {
            case let member? where member.mount === mount && !isShown:
                close(id)
                controller.send(.terminated(controller.members(of: id).map(\.id), .placementUnavailable))
            default: ()
            }
        case .window, .inline: ()
        }
    }

    private func makePanel(_ mount: Mount, for entry: OverlaySchedule.Entry, from base: PanelProfile, sharing edge: UnitPoint?) -> SurfacePanel<OverlayPanelContent> {
        let id = mount.id
        let isShared = edge != nil
        let content = OverlayPanelContent(mount: mount, sharedPlacement: edge, acceptsInput: entry.overlay.interaction.acceptsInput)
        let profile = base.admitting(entry.overlay, isShared: isShared)
        let transition: SurfaceTransitionConfiguration? = isShared || !entry.isAnimated ? .instant : nil
        let nested = makeController()
        let panel = SurfacePanel(profile: profile, transitionConfiguration: transition, overlays: nested, host: nested.panelHost) { content }
        panel.inheritedScope = mount.controller?.scope
        nested.presentingController = mount.controller
        panel.focusOwner = focusOwner(of: mount.controller?.hostWindow)
        panel.onDismiss = { [weak self] reason in self?.dismissed(mount, reason: reason) }
        nested.onUnhandledEscape = { mount.controller?.routeEscape(in: id) == true }
        switch edge {
        case .some where base.takesClicksOnCardsAlone: panel.setHitRegion { point, _ in mount.controller?.hasCard(at: point, inPanel: id) == true }
        case .some: ()
        case nil:
            panel.onPresented = { mount.controller?.send(.presented(id)) }
            panel.onInteractiveDismissRequest = { reason in reason == .escape ? mount.controller?.escape(id) : mount.controller?.send(.dismiss(id, reason, animated: true)) }
        }
        return panel
    }

    private func focusOwner(of host: NSWindow?) -> NSWindow? {
        let key = NSApp.keyWindow
        return host.flatMap { host in key.flatMap { key in key === host || owns(key) ? key : nil } }
    }

    private func dismissed(_ mount: Mount, reason: DismissReason) {
        switch members[mount.id] {
        case let closed? where closed.mount === mount:
            members[mount.id] = nil
            let controller = mount.controller
            mount.controller = nil
            let held = controller?.members(of: mount.id) ?? []
            let (leaving, live) = held.partitioned { $0.isLive || reason == .closed }
            let removals: [OverlaySchedule.Input] = leaving.map { .removed($0.id) }
            controller?.send(removals + [.terminated(live.map(\.id), .dismissed(reason))])
            closed.panel.overlays.invalidate()
        default: ()
        }
    }

    private func firstFreeStep(at placement: Overlay.Placement, in lane: Overlay.Lane) -> Int {
        let taken = Set(members.values.lazy.filter { $0.lane == lane.id && $0.placement == placement }.map(\.step))
        return lane.cascade == 0 ? 0 : (0...taken.count).first { !taken.contains($0) } ?? 0
    }
}

struct OverlayPanelContent: View {
    private struct Shown: Equatable {
        let cards: [Overlay.Presentation.ID]
        let exposure: OverlaySchedule.Exposure
    }

    @Environment(\.windowObserver) private var windowObserver
    @Environment(\.renderActivity) private var renderActivity

    @State private var focusStack = FocusRestoreStack()

    let mount: OverlayPanels.Mount
    let sharedPlacement: UnitPoint?
    let acceptsInput: Bool

    var body: some View {
        let controller = mount.controller
        let cards = mount.cards
        let presentation = sharedPlacement == nil ? controller?.presentation(mount.id) : nil
        let isVisible = windowObserver?.visibility.isEffectivelyVisible == true
        let exposure: OverlaySchedule.Exposure = isVisible ? .visible(acceptsInput: acceptsInput, activity: renderActivity) : .hidden
        Group {
            switch (controller, sharedPlacement, presentation) {
            case (let controller?, let placement?, _):
                OverlayStack(controller: controller, placement: placement, cards: cards, focusStack: focusStack, takesKeys: windowObserver?.isKey == true).coordinateSpace(.named(OverlaySpace.canvas))
            case (_, nil, let presentation?):
                OverlayBody(presentation: presentation, isVisible: isVisible, focus: (focusStack, true, windowObserver?.isKey == true)).suppressesPointerHover(
                    !(isVisible && acceptsInput && presentation.phase.isLive))
            case (_, _, _): EmptyView()
            }
        }.onChange(of: Shown(cards: sharedPlacement == nil ? [mount.id] : cards.map(\.id), exposure: exposure), initial: true) { _, shown in
            mount.controller?.send(shown.cards.map { .exposed($0, shown.exposure) })
        }.onChange(of: windowObserver?.isKey) { mount.controller?.disarmEscape() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Overlay.Lane {
    fileprivate var cascade: CGFloat {
        switch panels {
        case .shared: 0
        case .separate(let cascade): cascade
        }
    }
}

extension OverlaySchedule.Entry {
    fileprivate var dismissReason: DismissReason {
        switch phase {
        case .dismissing(.dismissed(let reason)): reason
        case .queued, .presenting, .presented, .confirmingClose, .dismissing, .finished: .programmatic
        }
    }
}

extension PanelPlacement {
    fileprivate var edge: UnitPoint {
        switch self {
        case .screen(let point, _, _): point
        case .anchored(_, .top, _, _, _), .beside(_, .top, _, _, _): .bottom
        case .anchored, .beside, .cursor, .notch, .frame: .top
        }
    }
}

extension PanelProfile {
    fileprivate func admitting(_ overlay: Overlay, isShared: Bool) -> Self {
        var profile = self
        let acceptsInput = overlay.interaction.acceptsInput
        profile.ignoresMouseEvents = ignoresMouseEvents || !acceptsInput
        (profile.keyFocus, profile.allowsMainWindow, profile.activatesApplication) = (acceptsInput ? keyFocus : .never, allowsMainWindow && acceptsInput, activatesApplication && acceptsInput)
        profile.dismissal = overlay.allowsInteractiveDismissal && !isShared ? dismissal : .manual
        profile.takesClicksOnCardsAlone = takesClicksOnCardsAlone && !isShared
        return profile
    }
}
