internal import Algorithms
public import AppKit
public import CasePaths
public import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension Overlay {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct PromptAction<Value: Sendable>: Sendable {
        @Init(label: "_") public var title: LocalizedStringResource
        public var role: ButtonRole?
        public var value: Value
    }
}

private struct ChoiceCard<Item: Identifiable & Sendable, Row: View>: View {
    @Environment(\.theme) private var theme
    @Environment(\.isOnGlass) private var isOnGlass

    @State private var selection: Item.ID?

    let title: LocalizedStringResource
    let items: [Item]
    let surface: SurfaceStyle.Tier?
    let choose: Overlay.Reply<Item>
    let row: @MainActor (Item) -> Row

    init(_ title: LocalizedStringResource, items: [Item], selection: Item.ID?, surface: SurfaceStyle.Tier?, choose: Overlay.Reply<Item>, row: @escaping @MainActor (Item) -> Row) {
        (self.title, self.items, self.surface, self.choose, self.row) = (title, items, surface, choose, row)
        _selection = State(initialValue: selection)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Text(title).textRole(.headline).accessibilityAddTraits(.isHeader).padding([.horizontal, .top], theme.spacing.sm)
            List(selection: $selection) {
                ForEach(items) { item in
                    Button {
                        choose(item)
                    } label: {
                        row(item).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                    }.buttonStyle(.plain).tag(item.id)
                }
            }.contextMenu(forSelectionType: Item.ID.self) { _ in
            } primaryAction: { ids in
                items.first { ids.contains($0.id) }.map(choose.callAsFunction)
            }.accessibilityLabel(Text(title)).scrollContentBackground(.hidden).fittedScrollHeight(maxHeight: theme.panels.choiceMaxHeight)
        }.frame(minWidth: theme.panels.choiceWidth.lowerBound, maxWidth: theme.panels.choiceWidth.upperBound).surface(isOnGlass ? nil : surface, in: theme.surfaceShape(.panel))
    }
}

@CasePathable @dynamicMemberLookup public enum HUDLayout: Equatable, Sendable {
    case compact
    case expanded
    case circular
    case notch(CGRect)

    private var descriptor: (spring: KeyPath<Motion, Spring>, closesWithSpring: Bool, scales: Bool, slides: Bool) {
        switch self {
        case .compact: (\.snappy, false, false, true)
        case .expanded: (\.bouncy, false, false, false)
        case .circular: (\.gentle, true, false, false)
        case .notch: (\.smooth, false, true, false)
        }
    }

    fileprivate func entrance(duration: TimeInterval, theme: Theme) -> (animation: Animation, scale: CGFloat, offset: CGFloat) {
        let style = descriptor
        return (style.scales ? .spring(duration: duration) : .easeOut(duration: duration), style.scales ? theme.motion.scaleFadeFactor : 1, style.slides ? theme.motion.slideFadeOffset : 0)
    }

    public func graphic(in theme: Theme) -> (diameter: CGFloat, lineWidth: CGFloat) {
        let gap = theme.spacing
        let size = theme.panels.hudSize
        return switch self {
        case .compact: (max(gap.lg, size.height - 2 * gap.sm), gap.xxs)
        case .expanded: (size.height + gap.lg, gap.xs)
        case .circular: (max(gap.xxl, theme.panels.hudDiameter - 2 * gap.xxl), gap.sm)
        case .notch(let frame): (max(0, frame.height - gap.sm), gap.xxs)
        }
    }

    public func overlay(at placement: PanelPlacement, profile: PanelProfile = .hud, timeout: Duration? = nil, queue: Overlay.Queue = .hud, motion: Motion? = nil) -> Overlay {
        let position = self[case: \.notch].map(PanelPlacement.frame) ?? placement
        var panel = profile
        panel.transition =
            profile.transition
            ?? motion.map { motion in
                let style = descriptor
                let duration = motion[keyPath: style.spring].duration
                return .init(openDuration: duration, closeDuration: style.closesWithSpring ? duration : motion.panelCloseDuration, closedScale: 1, anchor: .top)
            }
        return Overlay(queue: queue, placement: .panel(panel, at: position), timeout: timeout, interaction: profile.ignoresMouseEvents ? .passive : .nonmodal(), allowsInteractiveDismissal: false)
    }
}

public struct HUD<Content: View>: View {
    @Environment(\.theme) private var theme
    @Environment(\.isOnGlass) private var isOnGlass
    @Environment(\.motionPolicy) private var motion
    @Environment(\.overlayPresentation) private var presentation
    @State private var visible = false

    private let layout: HUDLayout
    private let width: CGFloat?
    private let minimumHeight: CGFloat?
    private let spacing: CGFloat?
    private let padding: EdgeInsets?
    private let surface: SurfaceStyle.Tier?
    private let content: (Bool) -> Content

    public init(
        _ layout: HUDLayout, width: CGFloat? = nil, minimumHeight: CGFloat? = nil, spacing: CGFloat? = nil, padding: EdgeInsets? = nil, surface: SurfaceStyle.Tier? = .panel,
        @ContentBuilder content: @escaping (_ hasAppeared: Bool) -> Content
    ) {
        (self.layout, self.width, self.minimumHeight, self.spacing) = (layout, width?.positiveFinite, minimumHeight?.positiveFinite, spacing?.nonnegativeFinite)
        (self.padding, self.surface, self.content) = (padding, surface, content)
    }

    public var body: some View {
        let duration = presentation?.overlay.placement.panel?.0.transition?.openDuration ?? theme.motion.panelOpenDuration
        let entrance = layout.entrance(duration: duration, theme: theme)
        let entered = visible || !motion.permitsMotion
        let (blur, scale, offset): (CGFloat, CGFloat, CGFloat) = entered ? (0, 1, 0) : (theme.spacing.sm, entrance.scale, entrance.offset)
        layoutContent(entered).blur(radius: blur).scaleEffect(scale, anchor: .top).offset(y: offset).onAppear { withAnimation(motion.permitsMotion ? entrance.animation : nil) { visible = true } }
    }

    @ContentBuilder private func layoutContent(_ entered: Bool) -> some View {
        let tier = isOnGlass ? nil : surface
        let gap = theme.spacing
        let size = theme.panels.hudSize
        let diameter = width ?? theme.panels.hudDiameter
        switch layout {
        case .compact:
            let margins = padding ?? EdgeInsets(top: gap.sm, leading: gap.md, bottom: gap.sm, trailing: gap.md)
            HStack(spacing: spacing ?? gap.sm) { content(entered) }.padding(margins).fixedSize(horizontal: false, vertical: true).frame(
                maxWidth: width ?? size.width, minHeight: minimumHeight ?? size.height
            ).surface(tier, in: theme.surfaceShape(.capsule))
        case .expanded:
            let margins = padding ?? EdgeInsets(top: gap.lg, leading: gap.lg, bottom: gap.lg, trailing: gap.lg)
            VStack(spacing: spacing ?? gap.lg) { content(entered) }.padding(margins).frame(width: width ?? size.width).surface(tier, in: theme.surfaceShape(.panel))
        case .circular:
            VStack(spacing: spacing ?? gap.sm) { content(entered) }.padding(padding ?? EdgeInsets()).frame(width: diameter, height: diameter).aspectRatio(1, contentMode: .fit).surface(
                tier, in: Circle())
        case .notch(let frame):
            let margins = padding ?? EdgeInsets(top: 0, leading: gap.lg, bottom: 0, trailing: gap.lg)
            HStack(spacing: spacing) { content(entered) }.padding(margins).frame(width: frame.width, height: frame.height).background(
                theme.surface.notch.compactFill, in: .rect(bottomLeadingRadius: theme.radii.panel, bottomTrailingRadius: theme.radii.panel))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlayController {
    public func confirm(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, severity: NSAlert.Style = .warning, action: LocalizedStringResource? = nil, role: ButtonRole? = nil,
        cancel: LocalizedStringResource? = nil, on window: NSWindow? = nil, configure: (NSAlert) -> Void = { _ in }
    ) async -> Bool {
        let answers = [Overlay.PromptAction(action ?? .confirm, role: role, value: true), .init(cancel ?? .cancel, role: .cancel, value: false)]
        return await ask(title, message: message, severity: severity, answers: answers, on: window, configure: configure) == true
    }

    public func prompt(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, severity: NSAlert.Style = .informational, placeholder: LocalizedStringResource? = nil, text: String = "",
        action: LocalizedStringResource? = nil, cancel: LocalizedStringResource? = nil, on window: NSWindow? = nil, configure: (NSTextField) -> Void = { _ in }
    ) async -> String? {
        let field = NSTextField(string: text)
        let submits = await confirm(title, message: message, severity: severity, action: action ?? LocalizedStringResource.ok, cancel: cancel, on: window) { alert in
            let width = scope.theme.panels.promptWidth
            field.placeholderString = placeholder?.resolved(in: scope.locale)
            field.setAccessibilityLabel(alert.messageText)
            field.frame.size.width = min(max(width.lowerBound, field.fittingSize.width), width.upperBound)
            configure(field)
            (alert.accessoryView, alert.window.initialFirstResponder) = (field, field)
        }
        return submits ? field.stringValue : nil
    }

    public func choose<Item: Identifiable & Sendable, Row: View>(
        _ title: LocalizedStringResource, from items: [Item], selection: Item.ID? = nil, overlay: Overlay = .palette, surface: SurfaceStyle.Tier? = .panel,
        @ContentBuilder row: @escaping @MainActor (Item) -> Row
    ) async -> Item? {
        let picked = selection.flatMap { id in items.first { $0.id == id } } ?? items.first
        return await present(overlay) { reply in ChoiceCard(title, items: items, selection: picked?.id, surface: surface, choose: reply, row: row) }
    }

    @discardableResult public func presentHUD(
        _ title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, icon: SymbolSource? = nil, tone: SolvedColorScheme.Role = .primary,
        overlay: Overlay = Overlay(.hud) { ($0.timeout, $0.allowsInteractiveDismissal) = (.seconds(1.5), false) }, surface: SurfaceStyle.Tier? = .panel, announces: Bool = true
    ) -> Overlay.Presentation {
        let wording: @Sendable (Locale) -> AttributedString = { locale in AttributedString([title, subtitle].compacted().map { $0.resolved(in: locale) }.joined(separator: "\n")) }
        return present(overlay, announcing: announces ? wording : nil) { [scope] in
            HUD(.compact, surface: surface) { _ in
                icon.map { Glyph($0).imageScale(.large).foregroundStyle(tone) }
                VStack(alignment: .leading, spacing: scope.theme.spacing.xxs) {
                    Text(title).textRole(.headline)
                    subtitle.map { Text($0).textRole(.subheadline).foregroundStyle(.secondary) }
                }
            }.accessibilityElement(children: .combine)
        }
    }

    public func ask<Value: Sendable>(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, severity: NSAlert.Style = .warning, answers: [Overlay.PromptAction<Value>], on window: NSWindow? = nil,
        configure: (NSAlert) -> Void = { _ in }
    ) async -> Value? {
        let (offered, cancels) = answers.partitioned { $0.role == .cancel }
        let shown = offered + cancels
        let response = await answer(on: window) {
            let (alert, locale) = (NSAlert(), scope.locale)
            (alert.messageText, alert.informativeText, alert.alertStyle) = (title.resolved(in: locale), message?.resolved(in: locale) ?? "", severity)
            shown.forEach { answer in
                let button = alert.addButton(withTitle: answer.title.resolved(in: locale))
                button.hasDestructiveAction = answer.role == .destructive
                button.keyEquivalent =
                    switch answer.role {
                    case .cancel: String(KeyEquivalent.escape.character)
                    case .destructive where button.keyEquivalent == String(KeyEquivalent.return.character): ""
                    default: button.keyEquivalent
                    }
            }
            configure(alert)
            return alert
        }
        let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return shown.indices.first { response?.rawValue == first + $0 }.map { shown[$0].value }
    }
}
