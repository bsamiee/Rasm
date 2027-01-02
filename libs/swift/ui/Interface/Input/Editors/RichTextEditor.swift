internal import Algorithms
internal import AppKit
private import CasePathsCore
internal import Color
public import Foundation
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum RichTextCommand: CaseIterable, Hashable, Sendable {
    case bold
    case italic
    case underline
    case strikethrough
    case inlineCode
    case clearFormatting

    fileprivate enum Mark {
        case intent(InlinePresentationIntent)
        case line(WritableKeyPath<AttributeContainer, Text.LineStyle?>, native: WritableKeyPath<AttributeContainer, NSUnderlineStyle?>)
        case clear

        var intent: InlinePresentationIntent {
            switch self {
            case .intent(let intent): intent
            case .line, .clear: []
            }
        }

        func isActive(in runs: [AttributeContainer]) -> Bool {
            switch self {
            case .intent(let intent): runs.allSatisfy { $0.inlinePresentationIntent?.contains(intent) == true }
            case .line(let line, let native): runs.allSatisfy { $0[keyPath: line] != nil || $0[keyPath: native]?.isEmpty == false }
            case .clear: false
            }
        }

        func apply(to attributes: inout AttributeContainer, turningOn isOn: Bool) {
            switch self {
            case .intent(let intent):
                let current = attributes.inlinePresentationIntent ?? []
                attributes.inlinePresentationIntent = isOn ? current.union(intent) : current.subtracting(intent)
                attributes.swiftUI.font = nil
                attributes[NativeFont<String>.self] = nil
            case .line(let line, let native):
                attributes[keyPath: line] = isOn ? .single : nil
                attributes[keyPath: native] = nil
            case .clear:
                attributes.inlinePresentationIntent = nil
                attributes.swiftUI.font = nil
                attributes.swiftUI.underlineStyle = nil
                attributes.swiftUI.strikethroughStyle = nil
                attributes.swiftUI.foregroundColor = nil
                attributes.swiftUI.backgroundColor = nil
                attributes[NativeFont<String>.self] = nil
                attributes.appKit.underlineStyle = nil
                attributes.appKit.strikethroughStyle = nil
                attributes.appKit.foregroundColor = nil
                attributes.appKit.backgroundColor = nil
            }
        }
    }

    var markdown: MarkdownFormat? { traits.markdown }

    fileprivate var traits: (label: (title: LocalizedStringResource, symbol: SystemSymbol), mark: Mark, markdown: MarkdownFormat?) {
        switch self {
        case .bold: ((.bold, .init("bold")), .intent(.stronglyEmphasized), .init(mark: "**", intent: .stronglyEmphasized))
        case .italic: ((.italic, .init("italic")), .intent(.emphasized), .init(mark: "*", intent: .emphasized))
        case .underline: ((.underline, .init("underline")), .line(\.underlineStyle, native: \.appKit.underlineStyle), nil)
        case .strikethrough: ((.strikethrough, .init("strikethrough")), .line(\.strikethroughStyle, native: \.appKit.strikethroughStyle), .init(mark: "~~", intent: .strikethrough))
        case .inlineCode: ((.inlineCode, .init("chevron.left.forwardslash.chevron.right")), .intent(.code), .init(mark: "`", intent: .code))
        case .clearFormatting: ((.clearFormatting, .init("eraser")), .clear, nil)
        }
    }

    public var label: (title: LocalizedStringResource, symbol: SystemSymbol) { traits.label }

    public static let markdown = allCases.filter { command in command.markdown != nil }

}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct RichTextEditor: View {
    @Init(.public, label: "_") private let title: LocalizedStringResource
    @Init(.public) private let text: Binding<AttributedString>
    @Init(.public) private let selection: Binding<AttributedTextSelection>?
    @Init(.public) private let prompt: Text?
    @Init(.public, default: Visibility.automatic) private let formattingBar: Visibility
    @Init(.public, default: RichTextCommand.allCases) private let commands: [RichTextCommand]

    @Init(.ignore) @Environment(\.theme) private var theme
    @Init(.ignore) @Environment(\.editorMetrics) private var metrics
    @Init(.ignore) @Environment(\.editorBehavior.height) private var height
    @Init(.ignore) @State private var localSelection = AttributedTextSelection()

    private var limits: (least: CGFloat, most: CGFloat?) {
        switch height {
        case .fills: (metrics.richTextMinimumHeight, nil)
        case .fits(let limits): (max(metrics.richTextFloorHeight, limits.lowerBound), max(metrics.richTextFloorHeight, limits.upperBound))
        }
    }

    public var body: some View {
        let placeholder = text.wrappedValue.characters.isEmpty ? prompt : nil
        TextEditor(text: text, selection: selection ?? $localSelection).attributedTextFormattingDefinition(RichTextFormatting(commands: commands)).scrollContentBackground(.hidden).font(
            theme.typography.body
        ).frame(minHeight: limits.least, maxHeight: limits.most).overlay(alignment: .topLeading) {
            placeholder?.foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.xs).allowsHitTesting(false).accessibilityHidden(true)
        }.fieldFrame().accessibilityLabel(Text(title)).accessibilityHint(placeholder ?? Text(verbatim: "")).modifier(
            RichTextCommandBar(commands: commands, visibility: formattingBar, active: active, apply: apply))
    }

    private func active(_ commands: [RichTextCommand]) -> Set<RichTextCommand> { (selection?.wrappedValue ?? localSelection).activeCommands(in: text.wrappedValue, among: commands) }

    private func apply(_ command: RichTextCommand) {
        let (selection, original) = (selection ?? $localSelection, text.wrappedValue)
        var (formatted, selected) = (original, selection.wrappedValue)
        formatted.apply(command, in: &selected)
        text.wrappedValue = formatted
        let accepted = text.wrappedValue
        let next: AttributedTextSelection =
            switch accepted {
            case formatted where accepted.utf8.elementsEqual(formatted.utf8): selected
            case original where accepted.utf8.elementsEqual(original.utf8): selection.wrappedValue
            default: selected.caret(from: formatted, in: accepted)
            }
        selection.commit(next)
    }
}

struct RichTextCommandBar: ViewModifier {
    let commands: [RichTextCommand]
    let visibility: Visibility
    var source: (document: EditorDocument, isEditable: Bool)?
    let active: ([RichTextCommand]) -> Set<RichTextCommand>
    let apply: (RichTextCommand) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.editorMetrics) private var metrics
    @Environment(\.editorBehavior.commandBarSurface) private var surface
    @Environment(\.editorBehavior.formattingShortcuts) private var shortcuts
    @Environment(\.isEnabled) private var isEnabled

    @FocusState private var isEditorFocused: Bool
    @FocusState private var focused: RichTextCommand?

    private var hasFocus: Bool { isEditorFocused || focused != nil }

    func body(content: Content) -> some View {
        let shown = visibility == .visible || visibility == .automatic && hasFocus
        let editable = isEnabled && source?.isEditable != false && source?.document.hasActiveInput != true
        let routing: (source: (@MainActor (KeyboardShortcut) -> Bool)?, keys: Set<KeyEquivalent>) =
            switch (visibility, source) {
            case (.hidden, .some) where editable: (receive, [])
            case (.hidden, nil) where editable: (nil, Set(commands.compactMap { shortcuts[$0]?.key }))
            case (.hidden, _), (.automatic, _), (.visible, _): (nil, [])
            @unknown default: (nil, [])
            }
        VStack(alignment: .leading, spacing: 0) {
            (shown && !commands.isEmpty ? bar : nil).disabled(!editable)
            content.focused($isEditorFocused).environment(\.editorBehavior.onCommandKey, routing.source).onFieldKey(routing.keys, phases: .down) { press in
                isEditorFocused && receive(KeyboardShortcut(press.key, modifiers: press.heldModifiers))
            }
        }.windowFocusScope()
    }

    private func receive(_ shortcut: KeyboardShortcut) -> Bool {
        let command = commands.first { shortcuts[$0] == shortcut }
        switch command {
        case let command?: apply(command)
        case nil: return false
        }
        return true
    }

    private var bar: some View {
        let shape = theme.surfaceShape(.control)
        let commands = Array(commands.uniqued())
        let active = active(commands)
        return HStack(spacing: theme.spacing.xxs) {
            ForEach(commands, id: \.self) { command in
                let style: (ink: SolvedColorScheme.Role, wash: SurfaceStyle.Tier?, traits: AccessibilityTraits) =
                    active.contains(command) ? (.accent, .wash(.selected), .isSelected) : (.primary, nil, [])
                Button {
                    apply(command)
                } label: {
                    Artwork.symbol(command.label.symbol).font(theme.typography.callout).foregroundStyle(theme.colors[style.ink]).frame(
                        minWidth: metrics.commandButtonSize.width, minHeight: metrics.commandButtonSize.height
                    ).contentShape(.rect).surface(style.wash, in: shape).accessibilityHidden(true)
                }.buttonStyle(.plain).focused($focused, equals: command).focusEffectDisabled().focusVisibleRing(isFocused: focused == command).accessibilityLabel(Text(command.label.title))
                    .accessibilityAddTraits(style.traits).keyboardShortcut(hasFocus ? shortcuts[command] : nil)
            }
            Spacer(minLength: 0)
        }.padding(theme.spacing.xxs).surface(surface, in: shape).padding(.bottom, theme.spacing.xs)
    }
}

public struct RichTextFormatting: AttributedTextFormattingDefinition, Sendable {
    public struct Emphasis<Scope: AttributeScope, AttributeKey: AttributedStringKey>: AttributedTextValueConstraint where AttributeKey.Value == InlinePresentationIntent {
        let allowed: InlinePresentationIntent

        public func constrain(_ container: inout Attributes) { container[AttributeKey.self] = container[AttributeKey.self]?.intersection(allowed) }
    }

    private let commands: Set<RichTextCommand>

    public init(commands: some Sequence<RichTextCommand> = RichTextCommand.allCases) { self.commands = Set(commands) }

    private var emphasis: InlinePresentationIntent { commands.reduce([]) { allowed, command in allowed.union(command.traits.mark.intent) } }

    public var body: some AttributedTextFormattingDefinition<AttributeScopes.SwiftUIAttributes> {
        AttributedTextFormatting.ValueConstraint(for: \.foregroundColor, values: [nil], default: nil)
        AttributedTextFormatting.ValueConstraint(for: \.backgroundColor, values: [nil], default: nil)
        AttributedTextFormatting.ValueConstraint(for: \.font, values: [nil], default: nil)
        AttributedTextFormatting.ValueConstraint(for: \.underlineStyle, values: commands.contains(.underline) ? [nil, .single] : [nil], default: nil)
        AttributedTextFormatting.ValueConstraint(for: \.strikethroughStyle, values: commands.contains(.strikethrough) ? [nil, .single] : [nil], default: nil)
        Emphasis<AttributeScopes.SwiftUIAttributes, AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute>(allowed: emphasis)
    }
}

private enum NativeFont<Value: Hashable & Sendable>: AttributedStringKey { static var name: String { AttributeScopes.AppKitAttributes.FontAttribute.name } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AttributedTextSelection {
    public func activeCommands(in text: AttributedString, among commands: [RichTextCommand] = RichTextCommand.allCases) -> Set<RichTextCommand> {
        let selected = Array(attributes(in: text))
        let runs = selected.isEmpty ? [typingAttributes(in: text)] : selected
        return Set(commands.filter { command in command.traits.mark.isActive(in: runs) })
    }

    fileprivate func caret(from proposed: AttributedString, in accepted: AttributedString) -> Self {
        let start =
            switch indices(in: proposed) {
            case .insertionPoint(let index): index
            case .ranges(let ranges): ranges.ranges.first?.lowerBound ?? proposed.startIndex
            }
        let offset = min(proposed.characters.distance(from: proposed.startIndex, to: start), accepted.characters.count)
        return Self(insertionPoint: accepted.characters.index(accepted.startIndex, offsetBy: offset))
    }
}

extension AttributedString {
    public mutating func apply(_ command: RichTextCommand, in selection: inout AttributedTextSelection) {
        let isOn = selection.activeCommands(in: self, among: [command]).isEmpty
        transformAttributes(in: &selection) { attributes in command.traits.mark.apply(to: &attributes, turningOn: isOn) }
    }
}

extension Font {
    func formatted(_ intent: InlinePresentationIntent) -> Self {
        let base = intent.contains(.code) ? monospaced() : self
        let emphasis = intent.contains(.stronglyEmphasized) ? base.bold() : base
        return intent.contains(.emphasized) ? emphasis.italic() : emphasis
    }
}
