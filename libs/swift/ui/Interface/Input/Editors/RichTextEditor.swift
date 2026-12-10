internal import Appearance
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

    private var traits: (symbolName: String, label: LocalizedStringResource) {
        switch self {
            case .bold: ("bold", LocalizedStringResource("Bold", bundle: #bundle))
            case .italic: ("italic", LocalizedStringResource("Italic", bundle: #bundle))
            case .underline: ("underline", LocalizedStringResource("Underline", bundle: #bundle))
            case .strikethrough: ("strikethrough", LocalizedStringResource("Strikethrough", bundle: #bundle))
            case .inlineCode: ("chevron.left.forwardslash.chevron.right", LocalizedStringResource("Inline Code", bundle: #bundle))
            case .clearFormatting: ("eraser", LocalizedStringResource("Clear Formatting", bundle: #bundle))
        }
    }

    public var symbolName: String { traits.symbolName }
    public var label: LocalizedStringResource { traits.label }
}

public struct RichTextFormattingDefinition: AttributedTextFormattingDefinition, Sendable {
    public typealias Scope = AttributeScopes.SwiftUIAttributes

    public init() {}

    public var body: some AttributedTextFormattingDefinition<Scope> {
        AttributedTextFormatting.EmptyDefinition<Scope>()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum RichTextFormatting: Sendable {
    public static func apply(
        _ command: RichTextCommand,
        to text: inout AttributedString,
        selection: inout AttributedTextSelection,
    ) {
        text.transformAttributes(in: &selection) { container in
            switch command {
                case .bold:
                    container.inlinePresentationIntent = (container.inlinePresentationIntent ?? []).symmetricDifference(.stronglyEmphasized)
                case .italic:
                    container.inlinePresentationIntent = (container.inlinePresentationIntent ?? []).symmetricDifference(.emphasized)
                case .underline:
                    container.underlineStyle = container.underlineStyle == nil ? .single : nil
                case .strikethrough:
                    container.strikethroughStyle = container.strikethroughStyle == nil ? .single : nil
                case .inlineCode:
                    container.inlinePresentationIntent = (container.inlinePresentationIntent ?? []).symmetricDifference(.code)
                case .clearFormatting:
                    container.inlinePresentationIntent = nil
                    container.underlineStyle = nil
                    container.strikethroughStyle = nil
                    container.foregroundColor = nil
                    container.backgroundColor = nil
            }
        }
    }

    public static func isActive(
        _ command: RichTextCommand,
        in text: AttributedString,
        selection: AttributedTextSelection,
    ) -> Bool {
        let attributes = selection.typingAttributes(in: text)
        return switch command {
            case .bold: attributes.inlinePresentationIntent?.contains(.stronglyEmphasized) == true
            case .italic: attributes.inlinePresentationIntent?.contains(.emphasized) == true
            case .underline: attributes.underlineStyle != nil
            case .strikethrough: attributes.strikethroughStyle != nil
            case .inlineCode: attributes.inlinePresentationIntent?.contains(.code) == true
            case .clearFormatting: false
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct RichTextEditor: View {
    private let title: LocalizedStringResource
    @Binding private var text: AttributedString
    private let externalSelection: Binding<AttributedTextSelection>?
    private let showsFormattingBar: Bool
    private let minimumHeight: CGFloat

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool
    @State private var localSelection = AttributedTextSelection()

    public init(
        _ title: LocalizedStringResource,
        text: Binding<AttributedString>,
        selection: Binding<AttributedTextSelection>? = nil,
        showsFormattingBar: Bool = true,
        minimumHeight: CGFloat = 140,
    ) {
        self.title = title
        _text = text
        externalSelection = selection
        self.showsFormattingBar = showsFormattingBar
        self.minimumHeight = minimumHeight.isFinite ? max(64, minimumHeight) : 140
    }

    private var activeSelection: Binding<AttributedTextSelection> {
        externalSelection ?? $localSelection
    }

    public var body: some View {
        let shape = theme.radii.concentricShape(tier: .card)

        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            if showsFormattingBar {
                formattingToolbar
            }

            TextEditor(text: $text, selection: activeSelection)
                .attributedTextFormattingDefinition(RichTextFormattingDefinition())
                .font(theme.typography.body)
                .scrollContentBackground(.hidden)
                .focused($isFocused)
                .frame(minHeight: minimumHeight)
                .padding(theme.spacing.sm)
                .surface(.field(isFocused: isFocused), in: shape)
                .accessibilityLabel(Text(title))
        }
    }

    private var formattingToolbar: some View {
        let barShape = theme.radii.concentricShape(tier: .control)
        return HStack(spacing: theme.spacing.xxs) {
            ForEach(RichTextCommand.allCases, id: \.self) { command in
                let active = RichTextFormatting.isActive(command, in: text, selection: activeSelection.wrappedValue)
                Button {
                    var currentSelection = activeSelection.wrappedValue
                    RichTextFormatting.apply(command, to: &text, selection: &currentSelection)
                    activeSelection.wrappedValue = currentSelection
                } label: {
                    Image(systemName: command.symbolName)
                        .font(theme.typography.callout)
                        .foregroundStyle(active ? theme.colors.accent : theme.colors.primary)
                        .frame(width: 26, height: 24)
                        .surface(active ? .selection(strength: .selected) : .opaque(.canvas), in: barShape)
                }
                .buttonStyle(.plain)
                .disabled(!isEnabled)
                .accessibilityLabel(Text(command.label))
                .accessibilityAddTraits(active ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(theme.spacing.xxs)
        .surface(.control(), in: barShape)
    }
}
