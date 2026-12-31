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

    @State private var selection: Item.ID?

    let title: LocalizedStringResource
    let items: [Item]
    let choose: Overlay.Reply<Item>
    let row: @MainActor (Item) -> Row

    var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.sm) {
            Text(title).textRole(.headline).accessibilityAddTraits(.isHeader).padding([.horizontal, .top], theme.spacing.sm)
            List(selection: $selection) {
                ForEach(items) { item in
                    Button {
                        choose(item)
                    } label: {
                        row(item).frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                    }.buttonStyle(.plain)
                }
            }.contextMenu(forSelectionType: Item.ID.self) { _ in
            } primaryAction: { ids in
                items.filter { ids.contains($0.id) }.prefix(1).forEach { choose($0) }
            }.scrollContentBackground(.hidden).frame(height: theme.panels.choiceMaxHeight)
        }.frame(minWidth: theme.panels.choiceWidth.lowerBound, maxWidth: theme.panels.choiceWidth.upperBound).surface(.panel, in: theme.surfaceShape(.panel)).onAppear { selection = items.first?.id }
    }
}

private struct HUDCard: View {
    @Environment(\.theme) private var theme

    let title: LocalizedStringResource
    let subtitle: LocalizedStringResource?
    let systemImage: String?
    let tone: SolvedColorScheme.Role

    var body: some View {
        HStack(spacing: theme.spacing.sm) {
            systemImage.map { Image(systemName: $0).imageScale(.large).foregroundStyle(theme.colors[tone]).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: theme.spacing.xxs) {
                Text(title).textRole(.headline)
                subtitle.map { Text($0).font(theme.typography.subheadline).foregroundStyle(.secondary) }
            }
        }.padding(.horizontal, theme.spacing.md).padding(.vertical, theme.spacing.sm).surface(.panel, in: theme.surfaceShape(.pill)).accessibilityElement(children: .combine)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OverlayController {
    public func ask<Value: Sendable>(
        _ title: LocalizedStringResource, message: LocalizedStringResource? = nil, severity: NSAlert.Style = .warning, answers: [Overlay.Answer<Value>], on window: NSWindow? = nil
    ) async -> Value? { await run(alert(title, message: message, severity: severity), answers: answers, on: window) }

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
        let alert = alert(title, message: message, severity: .informational)
        let field = NSTextField(string: text)
        field.placeholderString = placeholder?.resolved(in: scope.locale)
        field.setAccessibilityLabel(title.resolved(in: scope.locale))
        field.frame.size.width = scope.theme.panels.promptWidth.lowerBound
        (alert.accessoryView, alert.window.initialFirstResponder) = (field, field)
        let submits = await run(
            alert,
            answers: [Overlay.Answer(action ?? LocalizedStringResource("OK", bundle: .module), value: true), Overlay.Answer(cancel ?? LocalizedStringResource.cancel, role: .cancel, value: false)],
            on: window)
        return submits == true ? field.stringValue : nil
    }

    public func choose<Item: Identifiable & Sendable, Row: View>(
        _ title: LocalizedStringResource, from items: [Item], overlay: Overlay = .palette, @ContentBuilder row: @escaping @MainActor (Item) -> Row
    ) async -> Item? { await present(overlay) { reply in ChoiceCard(title: title, items: items, choose: reply, row: row) } }

    @discardableResult public func presentHUD(
        _ title: LocalizedStringResource, subtitle: LocalizedStringResource? = nil, systemImage: String? = nil, tone: SolvedColorScheme.Role = .primary, for duration: Duration = .seconds(1.5),
        overlay: Overlay = .hud
    ) -> Overlay.Presentation {
        let shown = Overlay(overlay) { ($0.timeout, $0.allowsInteractiveDismissal) = ($0.timeout ?? duration, false) }
        return present(
            shown, announcing: { locale in AttributedString([title, subtitle].compacted().map { $0.resolved(in: locale) }.joined(separator: ". ")) },
            content: { HUDCard(title: title, subtitle: subtitle, systemImage: systemImage, tone: tone) })
    }

    private func alert(_ title: LocalizedStringResource, message: LocalizedStringResource?, severity: NSAlert.Style) -> NSAlert {
        let alert = NSAlert()
        (alert.messageText, alert.informativeText, alert.alertStyle) = (title.resolved(in: scope.locale), message?.resolved(in: scope.locale) ?? "", severity)
        return alert
    }

    private func run<Value: Sendable>(_ alert: NSAlert, answers: [Overlay.Answer<Value>], on window: NSWindow?) async -> Value? {
        let (offered, cancels) = answers.partitioned { $0.role == .cancel }
        let shown = offered + cancels
        shown.forEach { answer in
            let button = alert.addButton(withTitle: answer.title.resolved(in: scope.locale))
            button.hasDestructiveAction = answer.role == .destructive
            button.keyEquivalent = answer.role == .cancel ? "\u{1b}" : answer.role == .destructive && button.keyEquivalent == "\r" ? "" : button.keyEquivalent
        }
        let response =
            switch panelHost.answer {
            case let answer?: await answer(alert)
            case nil: await self.answer(alert, on: window)
            }
        let index = response.map { $0.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue }
        return Task.isCancelled ? nil : index.flatMap { shown.indices.contains($0) ? shown[$0].value : nil }
    }
}
