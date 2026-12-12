internal import Appearance
internal import CoreGraphics
internal import Interaction
internal import SwiftUI
internal import Tagged
internal import WindowLayout
internal import WindowServer
internal import Windowing

// --- [TYPES] ---------------------------------------------------------------------------

extension SystemWindowCommand {
    fileprivate var traits: (title: LocalizedStringKey, shortcut: KeyboardShortcut, role: ButtonRole?) {
        switch self {
        case .close: ("Close", KeyboardShortcut("w"), nil)
        case .minimize: ("Minimize", KeyboardShortcut("m"), nil)
        case .minimizeOthers: ("Minimize Others", KeyboardShortcut("m", modifiers: [.command, .option]), nil)
        case .fullscreen: ("Fullscreen", KeyboardShortcut("f"), nil)
        case .hide: ("Hide App", KeyboardShortcut("h"), nil)
        case .quit: ("Quit App", KeyboardShortcut("q"), .destructive)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct SwitcherPanelView: View {
    static let size = CGSize(width: 720, height: 480)
    private static let steps: [KeyEquivalent: SwitcherNavigation] = [.leftArrow: .left, .rightArrow: .right, .upArrow: .up, .downArrow: .down, .home: .first, .end: .last]

    static var profile: PanelProfile {
        var profile = PanelArchetype.popover.profile
        (profile.level, profile.chrome) = (.floating, PanelArchetype.launcher.profile.chrome)
        return profile
    }

    let state: SwitcherState
    let policy: DesktopPolicy
    let capture: CaptureService
    let send: @Sendable (DesktopEvent) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.displayScale) private var displayScale
    @FocusState private var isFiltering: Bool
    @State private var query = ""
    @State private var hoveredID: WindowSnapshot.ID?
    @State private var frames: [WindowSnapshot.ID: CGImage] = [:]
    @State private var scroll = ScrollPosition(idType: WindowSnapshot.ID.self)

    var body: some View {
        let selectedID = state.selectedCandidate?.id
        VStack(alignment: .leading, spacing: theme.spacing.md) {
            HStack(spacing: theme.spacing.sm) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Filter windows", text: $query).textFieldStyle(.plain).focused($isFiltering).onSubmit { send(.switcherCommit) }.onKeyPress { press in
                    Self.steps[press.key].map { step in send(.execute(command: .switcherMove(direction: step))) }.map { _ in KeyPress.Result.handled } ?? .ignored
                }
                ForEach(policy.switcherProfiles, id: \.slot) { profile in
                    let isCurrent = profile.slot == state.profile.slot
                    Button {
                        send(.switcherOpen(slot: profile.slot))
                    } label: {
                        Text(verbatim: "\(profile.slot) \(profile.title)").font(theme.typography.caption.weight(.medium)).padding(.horizontal, theme.spacing.sm).padding(.vertical, theme.spacing.xs)
                            .background(theme.colors[isCurrent ? .selected : .hover], in: .capsule)
                    }.buttonStyle(.plain).keyboardShortcut(String(profile.slot).first.map { digit in KeyboardShortcut(KeyEquivalent(digit)) }).accessibilityAddTraits(isCurrent ? .isSelected : [])
                }
            }.padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).background(theme.colors.surface, in: .rect(cornerRadius: theme.radii.card))
            thumbnail(of: hoveredID ?? selectedID)
            ScrollView(.horizontal) {
                LazyHStack(spacing: theme.spacing.sm) {
                    ForEach(state.items, id: \.id) { candidate in
                        let isSelected = candidate.id == selectedID
                        let badges: [String?] = [candidate.spaceID == 0 ? nil : "S\(candidate.spaceID.rawValue)", state.groupCounts[candidate.id].flatMap { count in count > 1 ? "×\(count)" : nil }]
                        Button {
                            [DesktopEvent.switcherSelect(candidate.id), .switcherCommit].forEach(send)
                        } label: {
                            VStack(alignment: .leading, spacing: theme.spacing.xs) {
                                thumbnail(of: candidate.id).aspectRatio(1.6, contentMode: .fit).overlay(alignment: .topTrailing) {
                                    HStack(spacing: theme.spacing.xxs) {
                                        ForEach(badges.compactMap(\.self), id: \.self) { badge in
                                            Text(verbatim: badge).font(theme.typography.caption2.weight(.semibold).monospacedDigit()).padding(.horizontal, theme.spacing.xs).padding(
                                                .vertical, theme.spacing.xxs
                                            ).background(.ultraThinMaterial, in: .capsule)
                                        }
                                    }.padding(theme.spacing.xs)
                                }
                                HStack(spacing: theme.spacing.xs) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(candidate.title.isEmpty ? candidate.appName : candidate.title).font(theme.typography.callout.weight(.medium))
                                        Text(candidate.appName).font(theme.typography.caption2).foregroundStyle(.secondary)
                                    }.lineLimit(1)
                                    Spacer(minLength: 0)
                                    candidate.isMinimized ? Image(systemName: "minus.circle").font(theme.typography.caption2).foregroundStyle(.secondary).accessibilityLabel("Minimized") : nil
                                }
                            }.padding(theme.spacing.sm).background(theme.colors[.selected].opacity(isSelected ? 1 : 0), in: .rect(cornerRadius: theme.radii.panel)).contentShape(.rect)
                        }.buttonStyle(.plain).accessibilityAddTraits(isSelected ? .isSelected : []).containerRelativeFrame(.horizontal, count: policy.switcherColumns, spacing: theme.spacing.sm)
                            .contextMenu { actions(after: [.switcherSelect(candidate.id)]).labelStyle(.titleOnly) }.onHoverIntent(dwell: .asymmetric) { admitted in
                                hoveredID = admitted ? candidate.id : hoveredID.flatMap { current in current == candidate.id ? nil : current }
                            }.task {
                                frames[candidate.id] =
                                    (try? await capture.captureWindow(candidate.id.rawValue, scale: displayScale, longestSide: Int(Self.size.width * displayScale)).image) ?? frames[candidate.id]
                            }
                    }
                }.scrollTargetLayout()
            }.scrollPosition($scroll).scrollIndicators(.hidden).fixedSize(horizontal: false, vertical: true).onChange(of: selectedID, initial: true) { _, selected in
                selected.map { id in scroll.scrollTo(id: id, anchor: .center) }
            }
            HStack(spacing: theme.spacing.md) {
                actions(after: []).buttonStyle(.borderless).disabled(selectedID == nil)
                Spacer()
                Text("^[\(state.items.count) window](inflect: true)").monospacedDigit().foregroundStyle(.secondary)
            }.font(theme.typography.caption)
        }.padding(theme.spacing.md).frame(width: Self.size.width, height: Self.size.height).defaultFocus($isFiltering, true).onChange(of: query) { send(.switcherQueryChanged(query)) }
    }

    private func thumbnail(of id: WindowSnapshot.ID?) -> some View {
        let shape = RoundedRectangle(cornerRadius: theme.radii.card)
        let isSelected = state.selectedCandidate.map { selected in selected.id == id } ?? false
        return shape.fill(theme.colors.surface).overlay {
            switch id.flatMap({ shown in frames[shown] }) {
            case let image?: Image(decorative: image, scale: 1).resizable().scaledToFit()
            case nil: Image(systemName: "macwindow").font(theme.typography.title2).foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }.clipShape(shape).overlay { shape.strokeBorder(isSelected ? theme.colors.accent : theme.colors.border, lineWidth: isSelected ? 2 : 1) }
    }

    private func actions(after prelude: [DesktopEvent]) -> some View {
        ForEach(SystemWindowCommand.allCases, id: \.self) { action in
            let (title, shortcut, role) = action.traits
            let glyphs: String = zip([EventModifiers.control, .option, .shift, .command], "⌃⌥⇧⌘").filter { flag, _ in shortcut.modifiers.contains(flag) }.map { _, glyph in String(glyph) }.joined()
            Button(role: role) {
                prelude.forEach(send)
                send(.execute(command: .switcherAction(action: action)))
            } label: {
                Label {
                    Text(title)
                } icon: {
                    Text(verbatim: glyphs + shortcut.key.character.uppercased())
                }
            }.keyboardShortcut(shortcut)
        }
    }
}
