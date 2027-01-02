internal import Algorithms
internal import AppKit
internal import CasePaths
internal import Observation
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class OverlayPanels {
    @CasePathable @dynamicMemberLookup enum Mode {
        case shared(UnitPoint)
        case dedicated(Overlay.Presentation.ID)
    }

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
        let queue: Overlay.Queue.ID
        let step: Int

        @MainActor func dismissed(_ reason: DismissReason) {
            let controller = mount.controller
            mount.controller = nil
            let (leaving, live) = (controller?.members(of: mount.id) ?? []).partitioned { $0.isLive || reason == .closed }
            let removals: [OverlaySchedule.Input] = leaving.map { .removed($0.id) }
            controller?.send(removals + [.terminated(live.map(\.id), .dismissed(reason))])
            panel.overlays.invalidate()
        }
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
            let live = entries.first(where: \.isLive)
            switch (members[id], live, live?.overlay.placement.panel) {
            case (nil, let entry?, let placement?): open(id, for: entry, at: placement, cards: cards[id] ?? [], in: controller)
            case (nil, _, _): controller.send(entries.map { .removed($0.id) })
            case (let member?, nil, _) where entries[0].sharedPanel == nil: member.panel.dismiss(reason: entries[0].phase.dismissing?.dismissed ?? .programmatic, animated: entries[0].isAnimated)
            case (.some, _, _): return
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

    private func open(
        _ id: Overlay.Presentation.ID, for entry: OverlaySchedule.Entry, at placement: (PanelProfile, at: PanelPlacement, size: CGSize?), cards: [OverlayController.Card],
        in controller: OverlayController
    ) {
        let queue = controller[entry.overlay.queue]
        let mode = entry.sharedPanel.map { _ in Mode.shared(placement.at.edge) } ?? .dedicated(id)
        let step = mode.dedicated.map { _ in firstFreeStep(at: entry.overlay.placement, in: queue) } ?? 0
        let mount = Mount(id, controller: controller, cards: cards)
        let panel = makePanel(mount, for: entry, from: placement.0, mode: mode)
        members[id] = Member(mount: mount, panel: panel, placement: entry.overlay.placement, queue: queue.id, step: step)
        let isShown = panel.show(at: placement.at, size: placement.size, referenceScreen: controller.hostWindow?.screen, cascade: CGFloat(step) * queue.cascade)
        switch members[id] {
        case let member? where member.mount === mount && !isShown:
            close(id)
            controller.send(.terminated(controller.members(of: id).map(\.id), .placementUnavailable))
        case .some, nil: return
        }
    }

    private func makePanel(_ mount: Mount, for entry: OverlaySchedule.Entry, from base: PanelProfile, mode: Mode) -> SurfacePanel<OverlayPanelContent> {
        let id = mount.id
        let content = OverlayPanelContent(mount: mount, mode: mode, acceptsInput: entry.overlay.interaction.acceptsInput)
        let profile = base.admitting(entry.overlay, mode: mode)
        let transition: SurfaceTransitionConfiguration? = mode.dedicated != nil && entry.isAnimated ? nil : .instant
        let nested = makeController()
        let panel = SurfacePanel(profile: profile, transitionConfiguration: transition, overlays: nested, host: nested.panelHost) { content }
        panel.inheritedScope = mount.controller?.scope
        nested.presentingController = mount.controller
        panel.focusOwner = focusOwner(of: mount.controller?.hostWindow)
        panel.onDismiss = { [weak self] reason in self?.takeMember(for: mount)?.dismissed(reason) }
        nested.onUnhandledEscape = { mount.controller?.routeEscape(in: id) == true }
        switch mode {
        case .shared where base.takesClicksOnCardsAlone: panel.setHitRegion { point, _ in mount.controller?.hasCard(at: point, inPanel: id) == true }
        case .shared: return panel
        case .dedicated:
            panel.onPresented = { mount.controller?.send(.presented(id)) }
            panel.onInteractiveDismissRequest = { reason in
                switch reason {
                case .escape: mount.controller?.escape(id)
                case .programmatic, .backdrop, .gesture, .outsideClick, .resignedKey, .closed: mount.controller?.send(.dismiss(id, reason, animated: true))
                }
            }
        }
        return panel
    }

    private func focusOwner(of host: NSWindow?) -> NSWindow? {
        let key = NSApp.keyWindow
        return host.flatMap { host in key.flatMap { key in key === host || owns(key) ? key : nil } }
    }

    private func takeMember(for mount: Mount) -> Member? { members[mount.id]?.mount === mount ? members.removeValue(forKey: mount.id) : nil }

    private func firstFreeStep(at placement: Overlay.Placement, in queue: Overlay.Queue) -> Int {
        let taken = Set(members.values.lazy.filter { $0.queue == queue.id && $0.placement == placement }.map(\.step))
        return queue.cascade == 0 ? 0 : (0...taken.count).first { !taken.contains($0) } ?? 0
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
    let mode: OverlayPanels.Mode
    let acceptsInput: Bool

    var body: some View {
        let controller = mount.controller
        let cards = mount.cards
        let shownIDs = mode.dedicated.map { [$0] } ?? cards.map(\.id)
        let isVisible = windowObserver?.visibility.isEffectivelyVisible == true
        let exposure: OverlaySchedule.Exposure = isVisible ? .visible(acceptsInput: acceptsInput, activity: renderActivity) : .hidden
        Group {
            switch mode {
            case .shared(let placement):
                controller.map { controller in
                    OverlayStack(controller: controller, placement: placement, cards: cards, focusStack: focusStack, takesKeys: windowObserver?.isKey == true).coordinateSpace(
                        .named(OverlaySpace.canvas))
                }
            case .dedicated(let id):
                controller?.presentation(id).map { presentation in
                    OverlayBody(presentation: presentation, isVisible: isVisible, focus: (focusStack, true, windowObserver?.isKey == true)).suppressesPointerHover(
                        !(isVisible && acceptsInput && presentation.phase.isLive))
                }
            }
        }.onChange(of: Shown(cards: shownIDs, exposure: exposure), initial: true) { _, shown in mount.controller?.send(shown.cards.map { .exposed($0, shown.exposure) }) }.onChange(
            of: windowObserver?.isKey
        ) { mount.controller?.disarmEscape() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Overlay.Queue {
    fileprivate var cascade: CGFloat {
        switch panels {
        case .shared: 0
        case .separate(let cascade): cascade
        }
    }
}

extension PanelProfile {
    fileprivate func admitting(_ overlay: Overlay, mode: OverlayPanels.Mode) -> Self {
        var profile = self
        let acceptsInput = overlay.interaction.acceptsInput
        profile.ignoresMouseEvents = ignoresMouseEvents || !acceptsInput
        (profile.keyFocus, profile.allowsMainWindow, profile.activatesApplication) = (acceptsInput ? keyFocus : .never, allowsMainWindow && acceptsInput, activatesApplication && acceptsInput)
        profile.dismissal = overlay.allowsInteractiveDismissal && mode.dedicated != nil ? dismissal : .manual
        profile.takesClicksOnCardsAlone = takesClicksOnCardsAlone && mode.dedicated != nil
        return profile
    }
}
