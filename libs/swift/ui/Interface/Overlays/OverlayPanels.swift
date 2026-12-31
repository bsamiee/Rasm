internal import Algorithms
internal import AppKit
internal import Clocks
internal import Foundation
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor final class OverlayPanels {
    private struct Member {
        let panel: SurfacePanel<OverlayPanelContent>
        let placement: Overlay.Placement
        let lane: Overlay.Lane.ID
        let step: Int
    }

    private var members: [Overlay.Presentation.ID: Member] = [:]
    private let clock: AnyClock<Duration>
    private let host: PanelHost
    private weak var controller: OverlayController?

    init(of controller: OverlayController, on clock: AnyClock<Duration>, host: PanelHost) { (self.controller, self.clock, self.host) = (controller, clock, host) }

    // --- [READING]

    func panel(_ id: Overlay.Presentation.ID) -> SurfacePanel<OverlayPanelContent>? { members[id].flatMap { $0.panel.isPresented ? $0.panel : nil } }

    func owns(_ target: NSWindow) -> Bool { members.values.contains { member in member.panel.panelWindow.map { $0.owns(target) || member.panel.overlays.owns(target, from: $0) } == true } }

    func reportCards() { members.values.forEach { $0.panel.overlays.onCardsMoved?() } }

    // --- [PRESENTING]

    func update(_ entries: some Sequence<OverlaySchedule.Entry>, sharing shares: (OverlaySchedule.Entry) -> Bool) {
        let groups = OrderedDictionary(grouping: entries, by: \.panel)
        members.keys.filter { groups[$0] == nil }.forEach(close)
        groups.forEach { id, entries in
            switch (members[id], entries.first(where: \.isLive), entries[0]) {
            case (nil, let live?, _): open(id, for: live, isShared: shares(live))
            case (nil, nil, _): controller?.send(entries.map { .removed($0.id) })
            case (let member?, nil, let entry) where !shares(entry): member.panel.dismiss(reason: entry.dismissReason, animated: entry.isAnimated)
            case (.some, _, _): ()
            }
        }
    }

    private func close(_ id: Overlay.Presentation.ID) {
        let panel = members.removeValue(forKey: id)?.panel
        panel?.onDismiss = nil
        panel?.overlays.invalidate()
        panel?.dismiss(animated: false)
    }

    private func open(_ id: Overlay.Presentation.ID, for entry: OverlaySchedule.Entry, isShared: Bool) {
        switch entry.overlay.placement {
        case .panel(let base, let placement, let size):
            let lane = entry.overlay.lane
            let step = isShared ? 0 : firstFreeStep(at: entry.overlay.placement, in: lane)
            let panel = makePanel(id, for: entry, from: base, sharing: isShared ? placement.edge : nil)
            members[id] = Member(panel: panel, placement: entry.overlay.placement, lane: lane.id, step: step)
            let isShown = panel.show(at: placement, size: size, referenceScreen: controller?.hostWindow?.screen, cascade: CGFloat(step) * lane.cascade)
            members[id] = isShown ? members[id] : nil
            controller?.send(isShown ? [] : [.terminated(controller?.members(of: id).map(\.id) ?? [], .placementUnavailable)])
        case .window, .inline: ()
        }
    }

    private func makePanel(_ id: Overlay.Presentation.ID, for entry: OverlaySchedule.Entry, from base: PanelProfile, sharing edge: UnitPoint?) -> SurfacePanel<OverlayPanelContent> {
        let isShared = edge != nil
        let content = OverlayPanelContent(controller: controller, id: id, sharing: edge)
        let profile = base.admitting(entry.overlay, isShared: isShared)
        let transition: SurfaceTransitionConfiguration? = isShared || !entry.isAnimated ? .instant : nil
        let panel = SurfacePanel<OverlayPanelContent>(profile: profile, transitionConfiguration: transition, overlays: OverlayController(clock: clock, host: host), host: host) { content }
        panel.inheritedScope = controller?.scope
        panel.focusOwner = focusOwner(of: controller?.hostWindow)
        panel.onDismiss = { [weak self, weak panel] reason in self?.dismissed(id, by: panel, reason: reason) }
        switch edge {
        case .some where base.takesClicksOnCardsAlone: panel.setHitRegion { [weak controller] point, _ in controller?.hasCard(at: point, inPanel: id) == true }
        case .some: ()
        case nil:
            panel.onPresented = { [weak self, weak panel] in self?.presented(id, by: panel) }
            panel.onInteractiveDismissRequest = { [weak controller] reason in reason == .escape ? controller?.escape(id) : controller?.dismiss(id, reason: reason) }
        }
        return panel
    }

    private func focusOwner(of host: NSWindow?) -> NSWindow? {
        let key = NSApp.keyWindow
        return host.flatMap { host in key.flatMap { key in key === host || owns(key) ? key : nil } }
    }

    private func presented(_ id: Overlay.Presentation.ID, by panel: SurfacePanel<OverlayPanelContent>?) {
        let isMounted = members[id]?.panel === panel
        controller?.send(isMounted ? [.presented(id)] : [])
    }

    private func dismissed(_ id: Overlay.Presentation.ID, by panel: SurfacePanel<OverlayPanelContent>?, reason: DismissReason) {
        let closed = members[id]?.panel === panel ? members.removeValue(forKey: id) : nil
        let held: [OverlaySchedule.Entry] = closed == nil ? [] : controller?.members(of: id) ?? []
        let leaving = held.filter { entry in !entry.isLive && reason != .closed }
        let live = held.filter { entry in entry.isLive || reason == .closed }
        let removals: [OverlaySchedule.Input] = leaving.map { entry in .removed(entry.id) }
        controller?.send(removals + [.terminated(live.map(\.id), .dismissed(reason))])
        closed?.panel.overlays.invalidate()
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

    private weak var controller: OverlayController?
    private let id: Overlay.Presentation.ID
    private let sharedPlacement: UnitPoint?

    init(controller: OverlayController?, id: Overlay.Presentation.ID, sharing placement: UnitPoint?) { (self.controller, self.id, sharedPlacement) = (controller, id, placement) }

    var body: some View {
        let cards = controller?.cards.filter { $0.panel == id } ?? []
        let presentation = sharedPlacement == nil ? controller?.presentation(id) : nil
        let acceptsInput = (cards.first.flatMap { controller?.presentation($0.id) } ?? presentation)?.overlay.interaction.acceptsInput ?? false
        let isVisible = windowObserver.map { $0.isVisible && !$0.isOccluded } == true
        let exposure: OverlaySchedule.Exposure = isVisible ? .visible(acceptsInput: acceptsInput, activity: renderActivity) : .hidden
        Group {
            switch (controller, sharedPlacement, presentation) {
            case (let controller?, let placement?, _):
                OverlayStack(controller: controller, placement: placement, cards: cards, focusStack: focusStack, takesKeys: false, exposure: exposure).coordinateSpace(.named(OverlaySpace.canvas))
            case (_, nil, let presentation?):
                InlineOverlay(presentation, isVisible: isVisible).accessibilityHidden(!isVisible).onChange(of: windowObserver?.isKey) { controller?.disarmEscape(id) }.suppressesPointerHover(
                    !(isVisible && acceptsInput && presentation.phase.isLive))
            case (_, _, _): EmptyView()
            }
        }.onChange(of: Shown(cards: sharedPlacement == nil ? [id] : cards.map(\.id), exposure: exposure), initial: true) { _, shown in
            shown.cards.forEach { controller?.expose(shown.exposure, panel: $0) }
        }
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
