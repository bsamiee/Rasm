internal import Algorithms
public import AppKit
public import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

extension Overlay {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Answer<Value: Sendable>: Sendable {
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
                    row(item).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect).tag(item.id).simultaneousGesture(TapGesture().onEnded { choose(item) }).accessibilityAction {
                        choose(item)
                    }
                }
            }.contextMenu(forSelectionType: Item.ID.self) { _ in
            } primaryAction: { ids in
                items.first { ids.contains($0.id) }.map { choose($0) }
            }.accessibilityLabel(Text(title)).scrollContentBackground(.hidden).fittedScrollHeight(maxHeight: theme.panels.choiceMaxHeight)
        }.frame(minWidth: theme.panels.choiceWidth.lowerBound, maxWidth: theme.panels.choiceWidth.upperBound).surface(isOnGlass ? nil : surface, in: theme.surfaceShape(.panel))
    }
}

private struct HUDCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.isOnGlass) private var isOnGlass

    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource?
    let systemImage: String?
    let tone: SolvedColorScheme.Role
    let surface: SurfaceStyle.Tier?

    var body: some View {
        HStack(spacing: theme.spacing.sm) {
            systemImage.map { Image(systemName: $0).imageScale(.large).foregroundStyle(theme.colors[tone]).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                Text(title).textRole(.headline)
                subtitle.map { Text($0).font(theme.typography.subheadline).foregroundStyle(.secondary) }
            }
        }.padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).surface(isOnGlass ? nil : surface, in: theme.surfaceShape(.pill)).accessibilityElement(children: .combine)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlayController {
    public func ask<Value: Sendable>(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, severity: NSAlert.Style = .warning, answers: [Overlay.Answer<Value>], on window: NSWindow? = nil
    ) async -> Value? { await run(title, message: message, severity: severity, answers: answers, on: window) }

    public func confirm(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, action: LocalizedStringResource? = nil, role: ButtonRole? = nil, cancel: LocalizedStringResource? = nil,
        on window: NSWindow? = nil
    ) async -> Bool {
        let action = Overlay.Answer(action ?? LocalizedStringResource.confirm, role: role, value: true)
        return await ask(title, message: message, answers: [action, .init(cancel ?? LocalizedStringResource.cancel, role: .cancel, value: false)], on: window) == true
    }

    public func prompt(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, placeholder: LocalizedStringResource? = nil, text: String = "", action: LocalizedStringResource? = nil,
        cancel: LocalizedStringResource? = nil, on window: NSWindow? = nil
    ) async -> String? {
        let field = NSTextField(string: text)
        let submits = await run(
            title, message: message, severity: .informational,
            answers: [Overlay.Answer(action ?? LocalizedStringResource("OK", bundle: .module), value: true), Overlay.Answer(cancel ?? LocalizedStringResource.cancel, role: .cancel, value: false)],
            on: window
        ) { alert in
            field.placeholderString = placeholder?.resolved(in: scope.locale)
            field.setAccessibilityLabel(alert.messageText)
            field.frame.size.width = scope.theme.panels.promptWidth.lowerBound
            (alert.accessoryView, alert.window.initialFirstResponder) = (field, field)
        }
        return submits == true ? field.stringValue : nil
    }

    public func choose<Item: Identifiable & Sendable, Row: View>(
        _ title: LocalizedStringResource, from items: [Item], selection: Item.ID? = nil, overlay: Overlay = .palette, surface: SurfaceStyle.Tier? = .panel,
        @ContentBuilder row: @escaping @MainActor (Item) -> Row
    ) async -> Item? {
        let picked = selection.flatMap { id in items.first { $0.id == id } } ?? items.first
        return await present(overlay) { reply in ChoiceCard(title, items: items, selection: picked?.id, surface: surface, choose: reply, row: row) }
    }

    @discardableResult public func presentHUD(
        _ title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, systemImage: String? = nil, tone: SolvedColorScheme.Role = .primary, for duration: Duration = .seconds(1.5),
        overlay: Overlay = .hud, surface: SurfaceStyle.Tier? = .panel
    ) -> Overlay.Presentation {
        let shown = Overlay(overlay) { ($0.timeout, $0.interaction, $0.allowsInteractiveDismissal) = ($0.timeout ?? duration, .passive, false) }
        return present(
            shown, announcing: { locale in AttributedString([title, subtitle].compacted().map { $0.resolved(in: locale) }.joined(separator: "\n")) },
            content: { HUDCard(title: title, subtitle: subtitle, systemImage: systemImage, tone: tone, surface: surface) })
    }

    private func run<Value: Sendable>(
        _ title: LocalizedStringResource, message: LocalizedStringResource?, severity: NSAlert.Style, answers: [Overlay.Answer<Value>], on window: NSWindow?, configure: (NSAlert) -> Void = { _ in }
    ) async -> Value? {
        let (offered, cancels) = answers.partitioned { $0.role == .cancel }
        let shown = offered + cancels
        let response = await answer(on: window) {
            let (alert, locale) = (NSAlert(), scope.locale)
            (alert.messageText, alert.informativeText, alert.alertStyle) = (title.resolved(in: locale), message?.resolved(in: locale) ?? "", severity)
            shown.forEach { answer in
                let button = alert.addButton(withTitle: answer.title.resolved(in: locale))
                button.hasDestructiveAction = answer.role == .destructive
                button.keyEquivalent = answer.role == .cancel ? "\u{1b}" : answer.role == .destructive && button.keyEquivalent == "\r" ? "" : button.keyEquivalent
            }
            configure(alert)
            return alert
        }
        let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return shown.indices.first { response?.rawValue == first + $0 }.map { shown[$0].value }
    }
}
