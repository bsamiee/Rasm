internal import Appearance
internal import Interaction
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

    private var traits: (symbolName: String, label: LocalizedStringResource, intent: InlinePresentationIntent?) {
        switch self {
            case .bold: ("bold", LocalizedStringResource("Bold", bundle: .module), .stronglyEmphasized)
            case .italic: ("italic", LocalizedStringResource("Italic", bundle: .module), .emphasized)
            case .underline: ("underline", LocalizedStringResource("Underline", bundle: .module), nil)
            case .strikethrough: ("strikethrough", LocalizedStringResource("Strikethrough", bundle: .module), nil)
            case .inlineCode: ("chevron.left.forwardslash.chevron.right", LocalizedStringResource("Inline Code", bundle: .module), .code)
            case .clearFormatting: ("eraser", LocalizedStringResource("Clear Formatting", bundle: .module), nil)
        }
    }

    public var symbolName: String { traits.symbolName }
    public var label: LocalizedStringResource { traits.label }
    fileprivate var intent: InlinePresentationIntent? { traits.intent }
}

// --- [MODELS] --------------------------------------------------------------------------

public struct RichTextFormattingDefinition: AttributedTextFormattingDefinition, Sendable {
    public typealias Scope = AttributeScopes.SwiftUIAttributes

    private let font: Font

    public init(font: Font = .body) {
        self.font = font
    }

    public var body: some AttributedTextFormattingDefinition<Scope> {
        RichTextFontConstraint(font: font)
    }
}

private struct RichTextFontConstraint: AttributedTextValueConstraint {
    typealias Scope = AttributeScopes.SwiftUIAttributes
    typealias AttributeKey = Scope.FontAttribute

    let font: Font

    func constrain(_ container: inout Attributes) {
        guard let intent = container.foundation.inlinePresentationIntent,
            !intent.isDisjoint(with: [.stronglyEmphasized, .emphasized, .code])
        else { return }
        let base = intent.contains(.code) ? font.monospaced() : font
        let weight = intent.contains(.stronglyEmphasized) ? base.bold() : base
        container.font = intent.contains(.emphasized) ? weight.italic() : weight
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum RichTextFormatting: Sendable {
    public static func apply(
        _ command: RichTextCommand,
        to text: inout AttributedString,
        selection: inout AttributedTextSelection,
    ) {
        let enabled = !isActive(command, in: text, selection: selection)
        let intent = command.intent
        text.transformAttributes(in: &selection) { container in
            switch (command, intent) {
                case (_, let intent?):
                    let current = container.inlinePresentationIntent ?? []
                    container.inlinePresentationIntent = enabled ? current.union(intent) : current.subtracting(intent)
                    container.font = nil
                case (.underline, nil):
                    container.underlineStyle = enabled ? .single : nil
                case (.strikethrough, nil):
                    container.strikethroughStyle = enabled ? .single : nil
                case (.clearFormatting, nil):
                    container.inlinePresentationIntent = nil
                    container.font = nil
                    container.underlineStyle = nil
                    container.strikethroughStyle = nil
                    container.foregroundColor = nil
                    container.backgroundColor = nil
                case (.bold, nil), (.italic, nil), (.inlineCode, nil):
                    break
            }
        }
    }

    public static func isActive(
        _ command: RichTextCommand,
        in text: AttributedString,
        selection: AttributedTextSelection,
    ) -> Bool {
        let intent = command.intent
        let matches: (AttributeContainer) -> Bool = { attributes in
            switch (command, intent) {
                case (_, let intent?): attributes.inlinePresentationIntent?.contains(intent) == true
                case (.underline, nil): attributes.underlineStyle != nil
                case (.strikethrough, nil): attributes.strikethroughStyle != nil
                case (.clearFormatting, nil), (.bold, nil), (.italic, nil), (.inlineCode, nil): false
            }
        }
        return switch selection.indices(in: text) {
            case .ranges(let ranges) where !ranges.isEmpty: selection.attributes(in: text).allSatisfy(matches)
            case .insertionPoint, .ranges: matches(selection.typingAttributes(in: text))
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
    @FocusState private var focusedCommand: RichTextCommand?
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
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            if showsFormattingBar {
                formattingToolbar
            }

            TextEditor(text: $text, selection: activeSelection)
                .attributedTextFormattingDefinition(RichTextFormattingDefinition(font: theme.typography.body))
                .font(theme.typography.body)
                .scrollContentBackground(.hidden)
                .focused($isFocused)
                .frame(minHeight: minimumHeight)
                .modifier(FieldChromeModifier(isFocused: isFocused))
                .accessibilityLabel(Text(title))
        }
        .trackFocusModality()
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
                .focused($focusedCommand, equals: command)
                .focusEffectDisabled()
                .focusVisibleRing(isFocused: focusedCommand == command, tier: .control)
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
