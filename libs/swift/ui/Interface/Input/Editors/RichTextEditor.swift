internal import Algorithms
internal import AppKit
internal import Color
public import Foundation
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
    }

    public var symbolName: String { traits.symbolName }
    public var label: LocalizedStringResource { traits.label }

    var shortcut: KeyboardShortcut? {
        switch self {
        case .bold: KeyboardShortcut("b")
        case .italic: KeyboardShortcut("i")
        case .underline: KeyboardShortcut("u")
        case .strikethrough, .inlineCode, .clearFormatting: nil
        }
    }

    fileprivate var traits: (symbolName: String, label: LocalizedStringResource, mark: Mark) {
        switch self {
        case .bold: ("bold", LocalizedStringResource.bold, .intent(.stronglyEmphasized))
        case .italic: ("italic", LocalizedStringResource.italic, .intent(.emphasized))
        case .underline: ("underline", LocalizedStringResource.underline, .line(\.underlineStyle, native: \.appKit.underlineStyle))
        case .strikethrough: ("strikethrough", LocalizedStringResource.strikethrough, .line(\.strikethroughStyle, native: \.appKit.strikethroughStyle))
        case .inlineCode: ("chevron.left.forwardslash.chevron.right", LocalizedStringResource.inlineCode, .intent(.code))
        case .clearFormatting: ("eraser", LocalizedStringResource.clearFormatting, .clear)
        }
    }
}

public struct RichTextEditor: View {
    private let title: LocalizedStringResource
    private let text: Binding<AttributedString>
    private let selection: Binding<AttributedTextSelection>?
    private let formattingBar: Visibility
    private let commands: [RichTextCommand]
    private let prompt: Text?

    @Environment(\.theme) private var theme
    @Environment(\.editorMetrics) private var metrics
    @Environment(\.editorBehavior.height) private var height

    @FocusState private var isEditorFocused: Bool

    @State private var localSelection = AttributedTextSelection()

    public init(
        _ title: LocalizedStringResource, text: Binding<AttributedString>, selection: Binding<AttributedTextSelection>? = nil, prompt: Text? = nil, formattingBar: Visibility = .automatic,
        commands: [RichTextCommand] = RichTextCommand.allCases
    ) {
        self.title = title
        self.text = text
        self.selection = selection
        self.prompt = prompt
        self.formattingBar = formattingBar
        self.commands = commands
    }

    private var limits: (least: CGFloat, most: CGFloat?) {
        switch height {
        case .fills: (metrics.richTextMinimumHeight, nil)
        case .fits(let limits): (max(metrics.richTextFloorHeight, limits.lowerBound), max(metrics.richTextFloorHeight, limits.upperBound))
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RichTextCommandBar(commands: commands, visibility: formattingBar, isEditorFocused: isEditorFocused, active: active, apply: apply)

            TextEditor(text: text, selection: selection ?? $localSelection).attributedTextFormattingDefinition(RichTextFormatting(commands: commands)).scrollContentBackground(.hidden).font(
                theme.typography.body
            ).focused($isEditorFocused).onFieldKey(Set(commands.compactMap(\.shortcut?.key))) { press in
                press.phase == .down && press.heldModifiers == .command && commands.first { command in command.shortcut?.key == press.key }.map(apply) != nil
            }.frame(minHeight: limits.least, maxHeight: limits.most).overlay(alignment: .topLeading) {
                (text.wrappedValue.characters.isEmpty ? prompt : nil).map { prompt in
                    prompt.foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.xs).allowsHitTesting(false).accessibilityHidden(true)
                }
            }.fieldFrame().accessibilityLabel(Text(title))
        }.windowFocusScope()
    }

    private func active() -> Set<RichTextCommand> { (selection?.wrappedValue ?? localSelection).activeCommands(in: text.wrappedValue) }

    private func apply(_ command: RichTextCommand) {
        let (selection, original) = (selection ?? $localSelection, text.wrappedValue)
        var (formatted, selected) = (original, selection.wrappedValue)
        formatted.apply(command, in: &selected)
        text.wrappedValue = formatted
        let accepted = text.wrappedValue
        selection.wrappedValue =
            switch accepted {
            case formatted: selected
            case original: selection.wrappedValue
            default: selected.caret(from: formatted, in: accepted)
            }
    }
}

struct RichTextCommandBar: View {
    let commands: [RichTextCommand]
    let visibility: Visibility
    let isEditorFocused: Bool
    let active: () -> Set<RichTextCommand>
    let apply: (RichTextCommand) -> Void

    @Environment(\.theme) private var theme
    @Environment(\.editorMetrics) private var metrics

    @FocusState private var focused: RichTextCommand?

    var body: some View {
        switch visibility {
        case .automatic, .visible: bar
        case .hidden: EmptyView()
        }
    }

    private var bar: some View {
        let shape = theme.surfaceShape(.control)
        let active = active()
        return HStack(spacing: theme.spacing.xxs) {
            ForEach(Array(commands.uniqued()), id: \.self) { command in
                let isActive = active.contains(command)
                Button {
                    apply(command)
                } label: {
                    Image(systemName: command.symbolName).font(theme.typography.callout).foregroundStyle(theme.colors[isActive ? .accent : .primary]).frame(
                        width: metrics.commandButtonWidth, height: metrics.commandButtonHeight
                    ).surface(isActive ? .wash(.selected) : .opaque(.canvas), in: shape)
                }.buttonStyle(.plain).focused($focused, equals: command).focusEffectDisabled().focusVisibleRing(isFocused: focused == command).accessibilityLabel(Text(command.label))
                    .accessibilityAddTraits(isActive ? .isSelected : []).keyboardShortcut(isEditorFocused || focused != nil ? command.shortcut : nil)
            }
            Spacer(minLength: 0)
        }.padding(theme.spacing.xxs).surface(.control(), in: shape).padding(.bottom, theme.spacing.xs)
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
        commands.reduce(into: []) { allowed, command in
            switch command.traits.mark {
            case .intent(let intent): allowed.formUnion(intent)
            case .line, .clear: break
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
    public func activeCommands(in text: AttributedString) -> Set<RichTextCommand> {
        let selected = Array(attributes(in: text))
        let runs = selected.isEmpty ? [typingAttributes(in: text)] : selected
        return Set(
            RichTextCommand.allCases.filter { command in
                switch command.traits.mark {
                case .intent(let intent): runs.allSatisfy { run in run.inlinePresentationIntent?.contains(intent) ?? false }
                case .line(let line, _): runs.allSatisfy { run in run[keyPath: line] != nil }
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
        let isOn = !selection.activeCommands(in: self).contains(command)
        transformAttributes(in: &selection) { attributes in
            switch command.traits.mark {
            case .intent(let intent):
                let current = attributes.inlinePresentationIntent ?? []
                attributes.inlinePresentationIntent = isOn ? current.union(intent) : current.subtracting(intent)
                attributes.swiftUI.font = nil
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
