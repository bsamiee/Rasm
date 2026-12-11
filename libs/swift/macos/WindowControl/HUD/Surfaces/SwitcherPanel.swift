internal import AppKit
internal import Appearance
internal import Color
internal import Interaction
public import SwiftUI
public import WindowLayout
public import WindowServer
public import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

public enum SwitcherShortcut: Sendable {
    public static func inlineAction(for characters: String) -> SwitcherInlineAction? {
        switch characters.uppercased() {
            case "W": .close
            case "M": .toggleMinimize
            case "F": .toggleFullscreen
            case "H": .hideApp
            case "Q": .quitApp
            default: nil
        }
    }

    public static func profileSlot(for characters: String) -> Int? {
        guard characters.count == 1, let digit = Int(characters), (1...9).contains(digit) else {
            return nil
        }
        return digit
    }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct SwitcherVisualEntry<WindowID: Hashable & Sendable>: Identifiable, Sendable {
    public let candidate: SwitcherCandidate<WindowID>
    public let frame: CapturedWindowFrame?

    public var id: WindowID { candidate.id }

    public init(candidate: SwitcherCandidate<WindowID>, frame: CapturedWindowFrame? = nil) {
        self.candidate = candidate
        self.frame = frame
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

@Observable
@MainActor
public final class SwitcherPanelController<WindowID: Hashable & Sendable> {
    public var profiles: [SwitcherProfile]
    public var activeSlot: Int
    public var query: String
    public var candidates: [SwitcherCandidate<WindowID>]
    public var thumbnails: [WindowID: CapturedWindowFrame]
    public var activeAppBundleID: String?
    public var activeSpaceID: UInt64?
    public var activeDisplayID: UInt32?
    public var hoveredID: WindowID?
    public private(set) var selectedID: WindowID?

    public var activeProfile: SwitcherProfile {
        profiles.first { profile in profile.slot == activeSlot }
            ?? profiles.first
            ?? SwitcherProfile(slot: 1, title: "All Windows")
    }

    public var state: SwitcherState<WindowID> {
        SwitcherState.resolve(
            profile: activeProfile,
            candidates: candidates,
            activeAppBundleID: activeAppBundleID,
            activeSpaceID: activeSpaceID,
            activeDisplayID: activeDisplayID,
            query: query,
            selectedID: selectedID,
        )
    }

    public var hoveredFrame: CapturedWindowFrame? {
        let targetID = hoveredID ?? state.selectedCandidate?.id
        return targetID.flatMap { id in thumbnails[id] }
    }

    public init(
        profiles: [SwitcherProfile] = [SwitcherProfile(slot: 1, title: "All Windows")],
        activeSlot: Int = 1,
        candidates: [SwitcherCandidate<WindowID>] = [],
        thumbnails: [WindowID: CapturedWindowFrame] = [:],
        query: String = "",
        activeAppBundleID: String? = nil,
        activeSpaceID: UInt64? = nil,
        activeDisplayID: UInt32? = nil,
        selectedID: WindowID? = nil,
    ) {
        self.profiles = profiles.isEmpty ? [SwitcherProfile(slot: 1, title: "All Windows")] : profiles
        self.activeSlot = activeSlot
        self.candidates = candidates
        self.thumbnails = thumbnails
        self.query = query
        self.activeAppBundleID = activeAppBundleID
        self.activeSpaceID = activeSpaceID
        self.activeDisplayID = activeDisplayID
        self.selectedID = selectedID
    }

    public func update(
        candidates: [SwitcherCandidate<WindowID>],
        thumbnails: [WindowID: CapturedWindowFrame]? = nil,
        activeAppBundleID: String? = nil,
        activeSpaceID: UInt64? = nil,
        activeDisplayID: UInt32? = nil,
    ) {
        self.candidates = candidates
        if let thumbnails {
            self.thumbnails = thumbnails
        }
        self.activeAppBundleID = activeAppBundleID
        self.activeSpaceID = activeSpaceID
        self.activeDisplayID = activeDisplayID
        selectedID = state.selectedCandidate?.id
    }

    public func navigate(_ step: SwitcherNavigation, columns: Int = 4) {
        let updated = state.navigating(step, columns: columns)
        selectedID = updated.selectedCandidate?.id
    }

    public func selectProfile(slot: Int) {
        guard profiles.contains(where: { profile in profile.slot == slot }) else { return }
        activeSlot = slot
        selectedID = state.items.first?.id
    }

    public func selectCandidate(_ id: WindowID) {
        selectedID = id
    }

    public func handleKeyCharacter(
        _ characters: String,
        onAction: (SwitcherInlineAction, SwitcherCandidate<WindowID>) -> Void,
    ) -> Bool {
        if let slot = SwitcherShortcut.profileSlot(for: characters) {
            selectProfile(slot: slot)
            return true
        }
        if let action = SwitcherShortcut.inlineAction(for: characters),
            let selected = state.selectedCandidate
        {
            onAction(action, selected)
            return true
        }
        return false
    }

    public func makeSurfacePanel(
        makePanel: @escaping @MainActor () -> SurfacePanelWindow = { SurfacePanelWindow() },
        spaceBinder: @escaping @MainActor @Sendable (NSWindow) -> Void = { _ in },
        presenter: SurfacePanelPresenter = .live,
        onActivate: @escaping @MainActor (SwitcherCandidate<WindowID>) -> Void = { _ in },
        onInlineAction: @escaping @MainActor (SwitcherInlineAction, SwitcherCandidate<WindowID>) -> Void = { _, _ in },
    ) -> SurfacePanel<SwitcherPanelView<WindowID>> {
        let controller = self
        var profile = PanelArchetype.launcher.profile
        profile.collectionPolicy = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        profile.activatesApplication = false
        profile.allowsMainWindow = false
        profile.usesFirstMouse = true
        profile.prefersMouseMovedEvents = true
        return SurfacePanel(
            archetype: .launcher,
            profileOverride: profile,
            makePanel: makePanel,
            spaceBinder: spaceBinder,
            presenter: presenter,
        ) {
            SwitcherPanelView(
                controller: controller,
                onActivate: onActivate,
                onInlineAction: onInlineAction,
            )
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

private struct SwitcherSurfaceLayerView: NSViewRepresentable {
    let frame: CapturedWindowFrame

    func makeNSView(context _: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspect
        applyContents(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context _: Context) {
        applyContents(to: nsView)
    }

    private func applyContents(to view: NSView) {
        let nextContents: AnyObject = frame.surface ?? frame.image
        if (view.layer?.contents as AnyObject?) !== nextContents {
            view.layer?.contents = nextContents
        }
    }
}

private struct SwitcherThumbnailStripCard<WindowID: Hashable & Sendable>: View {
    @Environment(\.theme) private var theme

    let entry: SwitcherVisualEntry<WindowID>
    let isSelected: Bool
    let onHover: @MainActor (Bool) -> Void
    let onSelect: @MainActor () -> Void
    let onInlineAction: @MainActor (SwitcherInlineAction) -> Void

    var body: some View {
        let strokeStyle = isSelected ? theme.colors.accent : theme.colors.border
        let cardFill = isSelected ? theme.colors[.selected] : AdaptiveColor(uniform: .clear)

        return VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                thumbnailFrame(strokeStyle: strokeStyle)

                if entry.candidate.spaceID > 0 {
                    Text("S\(entry.candidate.spaceID)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(6)
                }
            }

            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.candidate.title.isEmpty ? entry.candidate.appName : entry.candidate.title)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(entry.candidate.appName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if entry.candidate.isMinimized {
                    Image(systemName: "minus.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Minimized")
                }
            }
            .frame(width: 172, alignment: .leading)
        }
        .padding(8)
        .background(cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHoverIntent(dwell: .asymmetric, onHover)
        .onTapGesture(perform: onSelect)
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            Button("Close (W)") { onInlineAction(.close) }
            Button("Minimize (M)") { onInlineAction(.toggleMinimize) }
            Button("Fullscreen (F)") { onInlineAction(.toggleFullscreen) }
            Button("Hide App (H)") { onInlineAction(.hideApp) }
            Button("Quit App (Q)", role: .destructive) { onInlineAction(.quitApp) }
        }
    }

    private func thumbnailFrame(strokeStyle: AdaptiveColor) -> some View {
        Group {
            if let frame = entry.frame {
                SwitcherSurfaceLayerView(frame: frame)
            } else {
                ZStack {
                    Rectangle().fill(theme.colors.surface)
                    Image(systemName: "macwindow")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .frame(width: 172, height: 108)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(strokeStyle, lineWidth: isSelected ? 2 : 1)
        }
    }
}

public struct SwitcherPanelView<WindowID: Hashable & Sendable>: View {
    private static var inlineShortcuts: [(label: String, action: SwitcherInlineAction)] {
        [
            ("W Close", .close),
            ("M Minimize", .toggleMinimize),
            ("F Fullscreen", .toggleFullscreen),
            ("H Hide", .hideApp),
            ("Q Quit", .quitApp),
        ]
    }

    @Environment(\.theme) private var theme

    public let controller: SwitcherPanelController<WindowID>
    public let onActivate: @MainActor (SwitcherCandidate<WindowID>) -> Void
    public let onInlineAction: @MainActor (SwitcherInlineAction, SwitcherCandidate<WindowID>) -> Void

    public init(
        controller: SwitcherPanelController<WindowID>,
        onActivate: @escaping @MainActor (SwitcherCandidate<WindowID>) -> Void = { _ in },
        onInlineAction: @escaping @MainActor (SwitcherInlineAction, SwitcherCandidate<WindowID>) -> Void = { _, _ in },
    ) {
        self.controller = controller
        self.onActivate = onActivate
        self.onInlineAction = onInlineAction
    }

    public var body: some View {
        let resolved = controller.state
        let selectedCandidate = resolved.selectedCandidate
        let entries = resolved.items.map { candidate in
            SwitcherVisualEntry(candidate: candidate, frame: controller.thumbnails[candidate.id])
        }

        VStack(alignment: .leading, spacing: 12) {
            searchHeader(resolved: resolved)

            if let previewFrame = controller.hoveredFrame {
                SwitcherSurfaceLayerView(frame: previewFrame)
                    .frame(maxWidth: .infinity, minHeight: 160, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(theme.colors.border, lineWidth: 1)
                    }
            }

            ScrollView(.horizontal) {
                LazyHStack(spacing: 10) {
                    ForEach(entries) { entry in
                        SwitcherThumbnailStripCard(
                            entry: entry,
                            isSelected: entry.id == selectedCandidate?.id,
                            onHover: { admitted in
                                controller.hoveredID =
                                    switch (admitted, controller.hoveredID == entry.id) {
                                        case (true, _): entry.id
                                        case (false, true): nil
                                        case (false, false): controller.hoveredID
                                    }
                            },
                            onSelect: {
                                controller.selectCandidate(entry.id)
                                onActivate(entry.candidate)
                            },
                            onInlineAction: { action in
                                onInlineAction(action, entry.candidate)
                            },
                        )
                    }
                }
                .padding(.horizontal, 4)
            }
            .scrollIndicators(.hidden)

            shortcutFooter(selectedCandidate: selectedCandidate, itemCount: resolved.items.count)
        }
        .padding(14)
        .frame(minWidth: 560)
    }

    private func searchHeader(resolved: SwitcherState<WindowID>) -> some View {
        @Bindable var bindableController = controller
        return HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Filter windows", text: $bindableController.query)
                .textFieldStyle(.plain)

            HStack(spacing: 6) {
                ForEach(controller.profiles, id: \.slot) { profile in
                    profileChip(profile: profile, isCurrent: resolved.profile.slot == profile.slot)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(theme.colors.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func profileChip(profile: SwitcherProfile, isCurrent: Bool) -> some View {
        let chipStyle = isCurrent ? theme.colors[.selected] : theme.colors[.hover]
        let titleText = "\(profile.slot) \(profile.title)"
        return Button {
            controller.selectProfile(slot: profile.slot)
        } label: {
            Text(titleText)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .background(chipStyle, in: Capsule())
    }

    private func shortcutFooter(selectedCandidate: SwitcherCandidate<WindowID>?, itemCount: Int) -> some View {
        HStack(spacing: 12) {
            ForEach(Self.inlineShortcuts, id: \.action) { shortcut in
                Button(shortcut.label) {
                    if let selectedCandidate {
                        onInlineAction(shortcut.action, selectedCandidate)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(selectedCandidate == nil)
            }
            Spacer()
            Text("\(itemCount) windows")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}
