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

private struct HUDCard: View {
    @Environment(\.theme) private var theme
    @Environment(\.isOnGlass) private var isOnGlass

    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource?
    let icon: SymbolSource?
    let tone: SolvedColorScheme.Role
    let surface: SurfaceStyle.Tier?

    var body: some View {
        HStack(spacing: theme.spacing.sm) {
            icon.map { Glyph($0).imageScale(.large).foregroundStyle(theme.colors[tone]) }
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                Text(title).textRole(.headline)
                subtitle.map { Text($0).font(theme.typography.subheadline).foregroundStyle(.secondary) }
            }
        }.padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).surface(isOnGlass ? nil : surface, in: theme.surfaceShape(.pill)).accessibilityElement(children: .combine)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlayController {
    public func confirm(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, severity: NSAlert.Style = .warning, action: LocalizedStringResource? = nil, role: ButtonRole? = nil,
        cancel: LocalizedStringResource? = nil, on window: NSWindow? = nil, configure: (NSAlert) -> Void = { _ in }
    ) async -> Bool {
        let answers = [Overlay.Answer(action ?? .confirm, role: role, value: true), .init(cancel ?? .cancel, role: .cancel, value: false)]
        return await ask(title, message: message, severity: severity, answers: answers, on: window, configure: configure) == true
    }

    public func prompt(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, severity: NSAlert.Style = .informational, placeholder: LocalizedStringResource? = nil, text: String = "",
        action: LocalizedStringResource? = nil, cancel: LocalizedStringResource? = nil, on window: NSWindow? = nil, configure: (NSTextField) -> Void = { _ in }
    ) async -> String? {
        let field = NSTextField(string: text)
        let submits = await confirm(title, message: message, severity: severity, action: action ?? LocalizedStringResource("OK", bundle: .module), cancel: cancel, on: window) { alert in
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
        return present(overlay, announcing: announces ? wording : nil) { HUDCard(title: title, subtitle: subtitle, icon: icon, tone: tone, surface: surface) }
    }

    public func ask<Value: Sendable>(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, severity: NSAlert.Style = .warning, answers: [Overlay.Answer<Value>], on window: NSWindow? = nil,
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
                switch answer.role {
                case .cancel: button.keyEquivalent = String(KeyEquivalent.escape.character)
                case .destructive where button.keyEquivalent == String(KeyEquivalent.return.character): button.keyEquivalent = ""
                default: ()
                }
            }
            configure(alert)
            return alert
        }
        let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return shown.indices.first { response?.rawValue == first + $0 }.map { shown[$0].value }
    }
}
