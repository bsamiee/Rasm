internal import Appearance
public import Foundation
internal import Interaction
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
        case line(WritableKeyPath<AttributeContainer, Text.LineStyle?>)
        case clear
    }

    fileprivate var traits: (symbolName: String, label: LocalizedStringResource, mark: Mark) {
        switch self {
        case .bold: ("bold", LocalizedStringResource("Bold", bundle: .module), .intent(.stronglyEmphasized))
        case .italic: ("italic", LocalizedStringResource("Italic", bundle: .module), .intent(.emphasized))
        case .underline: ("underline", LocalizedStringResource("Underline", bundle: .module), .line(\.underlineStyle))
        case .strikethrough: ("strikethrough", LocalizedStringResource("Strikethrough", bundle: .module), .line(\.strikethroughStyle))
        case .inlineCode: ("chevron.left.forwardslash.chevron.right", LocalizedStringResource("Inline Code", bundle: .module), .intent(.code))
        case .clearFormatting: ("eraser", LocalizedStringResource("Clear Formatting", bundle: .module), .clear)
        }
    }

    public var symbolName: String { traits.symbolName }
    public var label: LocalizedStringResource { traits.label }
}

// --- [MODELS] --------------------------------------------------------------------------

private struct IntentFontConstraint<Scope: AttributeScope>: AttributedTextValueConstraint {
    let font: Font

    func constrain(_ attributes: inout AttributedTextFormatting.AttributeContainerProxy<Scope, AttributeScopes.SwiftUIAttributes.FontAttribute>) {
        let intents = attributes.inlinePresentationIntent ?? []
        let styles: [(intent: InlinePresentationIntent, apply: (Font) -> Font)] = [
            (.code, { base in base.monospaced() }), (.stronglyEmphasized, { base in base.bold() }), (.emphasized, { base in base.italic() })
        ]
        attributes.font = styles.reduce(Font?.none) { styled, style in intents.contains(style.intent) ? style.apply(styled ?? font) : styled } ?? attributes.font
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension AttributedTextSelection {
    public func activeCommands(in text: AttributedString) -> Set<RichTextCommand> {
        let runs = [typingAttributes(in: text)] + attributes(in: text)
        return Set(
            RichTextCommand.allCases.filter { command in
                switch command.traits.mark {
                case .intent(let intent): runs.allSatisfy { run in run.inlinePresentationIntent?.contains(intent) ?? false }
                case .line(let line): runs.allSatisfy { run in run[keyPath: line] != nil }
                case .clear: false
                }
            })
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
                attributes.font = nil
            case .line(let line): attributes[keyPath: line] = isOn ? .single : nil
            case .clear:
                attributes.inlinePresentationIntent = nil
                attributes.font = nil
                attributes.underlineStyle = nil
                attributes.strikethroughStyle = nil
                attributes.foregroundColor = nil
                attributes.backgroundColor = nil
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct RichTextEditor: View {
    private let title: LocalizedStringResource
    @Binding private var text: AttributedString
    private let externalSelection: Binding<AttributedTextSelection>?
    private let formattingBar: Visibility
    private let minimumHeight: CGFloat

    @Environment(\.theme) private var theme
    @FocusState private var isFocused: Bool
    @FocusState private var focusedCommand: RichTextCommand?
    @State private var localSelection = AttributedTextSelection()

    public init(
        _ title: LocalizedStringResource, text: Binding<AttributedString>, selection: Binding<AttributedTextSelection>? = nil, formattingBar: Visibility = .automatic, minimumHeight: CGFloat = 140
    ) {
        self.title = title
        _text = text
        externalSelection = selection
        self.formattingBar = formattingBar
        self.minimumHeight = minimumHeight.isFinite ? max(64, minimumHeight) : 140
    }

    private var selection: Binding<AttributedTextSelection> { externalSelection ?? $localSelection }

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch formattingBar {
            case .automatic, .visible: commandBar
            case .hidden: EmptyView()
            }

            TextEditor(text: $text, selection: selection).attributedTextFormattingDefinition(IntentFontConstraint<AttributeScopes.SwiftUIAttributes>(font: theme.typography.body)).font(
                theme.typography.body
            ).scrollContentBackground(.hidden).focused($isFocused).frame(minHeight: minimumHeight).modifier(FieldChromeModifier(isFocused: isFocused)).accessibilityLabel(Text(title))
        }.trackFocusModality()
    }

    private var commandBar: some View {
        let shape = theme.radii.concentricShape(tier: .control)
        let active = selection.wrappedValue.activeCommands(in: text)
        return HStack(spacing: theme.spacing.xxs) {
            ForEach(RichTextCommand.allCases, id: \.self) { command in
                let isActive = active.contains(command)
                Button {
                    text.apply(command, in: &selection.wrappedValue)
                } label: {
                    Image(systemName: command.symbolName).font(theme.typography.callout).foregroundStyle(theme.colors[isActive ? .accent : .primary]).frame(width: 26, height: 24).surface(
                        isActive ? .selection(strength: .selected) : .opaque(.canvas), in: shape)
                }.buttonStyle(.plain).focused($focusedCommand, equals: command).focusEffectDisabled().focusVisibleRing(isFocused: focusedCommand == command).accessibilityLabel(Text(command.label))
                    .accessibilityAddTraits(isActive ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }.padding(theme.spacing.xxs).surface(.control(), in: shape)
    }
}
