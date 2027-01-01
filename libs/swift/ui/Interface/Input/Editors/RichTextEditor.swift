internal import Algorithms
internal import AppKit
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
        case intent(MarkdownFormat)
        case line(WritableKeyPath<AttributeContainer, Text.LineStyle?>, native: WritableKeyPath<AttributeContainer, NSUnderlineStyle?>)
        case clear
    }

    public var symbolName: String { traits.symbolName }
    public var label: LocalizedStringResource { traits.label }

    public static let markdown = allCases.filter { command in command.markdown != nil }

    var markdown: MarkdownFormat? {
        switch traits.mark {
        case .intent(let format): format
        case .line where self == .strikethrough: MarkdownFormat(mark: "~~", intent: .strikethrough)
        case .line, .clear: nil
        }
    }

    fileprivate var traits: (symbolName: String, label: LocalizedStringResource, mark: Mark) {
        switch self {
        case .bold: ("bold", .bold, .intent(.init(mark: "**", intent: .stronglyEmphasized)))
        case .italic: ("italic", .italic, .intent(.init(mark: "*", intent: .emphasized)))
        case .underline: ("underline", .underline, .line(\.underlineStyle, native: \.appKit.underlineStyle))
        case .strikethrough: ("strikethrough", .strikethrough, .line(\.strikethroughStyle, native: \.appKit.strikethroughStyle))
        case .inlineCode: ("chevron.left.forwardslash.chevron.right", .inlineCode, .intent(.init(mark: "`", intent: .code)))
        case .clearFormatting: ("eraser", .clearFormatting, .clear)
        }
    }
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
        switch accepted {
        case formatted where accepted.utf8.elementsEqual(formatted.utf8): selection.wrappedValue = selected
        case original where accepted.utf8.elementsEqual(original.utf8): ()
        default: selection.wrappedValue = selected.caret(from: formatted, in: accepted)
        }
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
        let hidden = visibility == .hidden && editable
        VStack(alignment: .leading, spacing: 0) {
            (shown && !commands.isEmpty ? bar : nil).disabled(!editable)
            content.focused($isEditorFocused).environment(\.editorBehavior.onCommandKey, hidden && source != nil ? receive : nil).onFieldKey(
                hidden && source == nil ? Set(commands.compactMap { command in shortcuts[command]?.key }) : [], phases: .down
            ) { press in isEditorFocused && receive(KeyboardShortcut(press.key, modifiers: press.heldModifiers)) }
        }.windowFocusScope()
    }

    private func receive(_ shortcut: KeyboardShortcut) -> Bool {
        commands.first { command in shortcuts[command].map { binding in binding.key == shortcut.key && binding.modifiers == shortcut.modifiers } == true }.map(apply) != nil
    }

    private var bar: some View {
        let shape = theme.surfaceShape(.control)
        let commands = Array(commands.uniqued())
        let active = active(commands)
        return HStack(spacing: theme.spacing.xxs) {
            ForEach(commands, id: \.self) { command in
                let isActive = active.contains(command)
                Button {
                    apply(command)
                } label: {
                    Image(systemName: command.symbolName).font(theme.typography.callout).foregroundStyle(theme.colors[isActive ? .accent : .primary]).frame(
                        minWidth: metrics.commandButtonWidth, minHeight: metrics.commandButtonHeight
                    ).contentShape(.rect).surface(isActive ? .wash(.selected) : nil, in: shape).accessibilityHidden(true)
                }.buttonStyle(.plain).focused($focused, equals: command).focusEffectDisabled().focusVisibleRing(isFocused: focused == command).accessibilityLabel(Text(command.label))
                    .accessibilityAddTraits(isActive ? .isSelected : []).keyboardShortcut(hasFocus ? shortcuts[command] : nil)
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

    private var emphasis: InlinePresentationIntent {
        commands.reduce([]) { allowed, command in
            switch command.traits.mark {
            case .intent(let format): allowed.union(format.intent)
            case .line, .clear: allowed
            }
        }
    }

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
        return Set(
            commands.filter { command in
                switch command.traits.mark {
                case .intent(let format): runs.allSatisfy { run in run.inlinePresentationIntent?.contains(format.intent) ?? false }
                case .line(let line, let native): runs.allSatisfy { run in run[keyPath: line] != nil || run[keyPath: native]?.isEmpty == false }
                case .clear: false
                }
            })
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
        transformAttributes(in: &selection) { attributes in
            switch command.traits.mark {
            case .intent(let format):
                let current = attributes.inlinePresentationIntent ?? []
                attributes.inlinePresentationIntent = isOn ? current.union(format.intent) : current.subtracting(format.intent)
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
}

extension Font {
    func formatted(_ intent: InlinePresentationIntent) -> Self {
        let base = intent.contains(.code) ? monospaced() : self
        let emphasis = intent.contains(.stronglyEmphasized) ? base.bold() : base
        return intent.contains(.emphasized) ? emphasis.italic() : emphasis
    }
}
