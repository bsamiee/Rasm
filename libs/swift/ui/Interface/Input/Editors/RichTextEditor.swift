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

    fileprivate var shortcut: KeyboardShortcut? {
        switch self {
        case .bold: KeyboardShortcut("b")
        case .italic: KeyboardShortcut("i")
        case .underline: KeyboardShortcut("u")
        case .strikethrough, .inlineCode, .clearFormatting: nil
        }
    }
}

@MemberwiseInit(.public) public struct EditorMetrics: Hashable, Sendable {
    public static let standard = Self()

    public var richTextMinimumHeight: CGFloat = 140
    public var richTextFloorHeight: CGFloat = 64
    public var commandButtonWidth: CGFloat = 26
    public var commandButtonHeight: CGFloat = 24
    public var textContainerHorizontalInset: CGFloat = 8
    public var textContainerVerticalInset: CGFloat = 8
    public var gutterMinimumWidth: CGFloat = 38
    public var gutterHorizontalPadding: CGFloat = 20
    public var gutterDiffMarkerWidth: CGFloat = 3
    public var gutterBreakpointDiameter: CGFloat = 6
    public var gutterDiagnosticSize: CGFloat = 10
    public var blockquoteBarWidth: CGFloat = 3

    public var textContainerInset: CGSize { CGSize(width: textContainerHorizontalInset, height: textContainerVerticalInset) }
}

public struct RichTextEditor: View {
    private let title: LocalizedStringResource
    private let text: Binding<AttributedString>
    private let selection: Binding<AttributedTextSelection>?
    private let formattingBar: Visibility
    private let commands: [RichTextCommand]
    private let requestedMinimumHeight: CGFloat?
    private let prompt: Text?

    @Environment(\.theme) private var theme
    @Environment(\.editorMetrics) private var metrics
    @FocusState private var isEditorFocused: Bool
    @State private var localSelection = AttributedTextSelection()

    public init(
        _ title: LocalizedStringResource, text: Binding<AttributedString>, selection: Binding<AttributedTextSelection>? = nil, prompt: Text? = nil, formattingBar: Visibility = .automatic,
        commands: [RichTextCommand] = RichTextCommand.allCases, minimumHeight: CGFloat? = nil
    ) {
        self.title = title
        self.text = text
        self.selection = selection
        self.prompt = prompt
        self.formattingBar = formattingBar
        self.commands = commands
        requestedMinimumHeight = minimumHeight
    }

    private var minimumHeight: CGFloat { requestedMinimumHeight.flatMap { value in value.isFinite ? max(metrics.richTextFloorHeight, value) : nil } ?? metrics.richTextMinimumHeight }

    public var body: some View {
        let isEmpty = text.wrappedValue.characters.isEmpty
        return VStack(alignment: .leading, spacing: 0) {
            RichTextCommandBar(commands: commands, visibility: formattingBar, isEditorFocused: isEditorFocused, active: active, apply: apply)

            TextEditor(text: text, selection: selection ?? $localSelection).attributedTextFormattingDefinition(RichTextFormatting(commands: commands)).scrollContentBackground(.hidden).font(theme.typography.body).focused($isEditorFocused).frame(minHeight: minimumHeight)
                .overlay(alignment: .topLeading) {
                    (isEmpty ? prompt : nil).map { prompt in prompt.foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.xs).allowsHitTesting(false).accessibilityHidden(true) }
                }.fieldFrame().accessibilityLabel(Text(title))
        }.windowFocusScope()
    }

    private func active() -> Set<RichTextCommand> { (selection?.wrappedValue ?? localSelection).activeCommands(in: text.wrappedValue) }

    private func apply(_ command: RichTextCommand) {
        let selection = selection ?? $localSelection
        var (formatted, selected) = (text.wrappedValue, selection.wrappedValue)
        formatted.apply(command, in: &selected)
        text.wrappedValue = formatted
        selection.wrappedValue = selected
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
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focused: RichTextCommand?

    var body: some View {
        switch visibility {
        case .automatic, .visible: bar
        case .hidden: shortcuts
        }
    }

    private var bar: some View {
        let shape = theme.surfaceShape(.control)
        let active = active()
        return HStack(spacing: theme.spacing.xxs) {
            ForEach(commands, id: \.self) { command in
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

    private var shortcuts: some View {
        ZStack {
            ForEach(commands.filter { command in command.shortcut != nil }, id: \.self) { command in
                Button {
                    apply(command)
                } label: {
                    EmptyView()
                }.buttonStyle(.plain).focusable(false).keyboardShortcut(isEditorFocused && isEnabled ? command.shortcut : nil)
            }
        }.frame(width: 0, height: 0).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }
}

public struct RichTextFormatting: AttributedTextFormattingDefinition {
    public struct Emphasis: AttributedTextValueConstraint {
        let allowed: InlinePresentationIntent

        public func constrain(
            _ container: inout AttributedTextFormatting.AttributeContainerProxy<
                AttributeScopes.SwiftUIAttributes, AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute
            >
        ) {
            let key = AttributeScopes.FoundationAttributes.InlinePresentationIntentAttribute.self
            container[key] = container[key]?.intersection(allowed)
        }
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
        Emphasis(allowed: emphasis)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var editorMetrics: EditorMetrics = .standard }

extension View { public func editorMetrics(_ metrics: EditorMetrics) -> some View { environment(\.editorMetrics, metrics) } }

extension AttributedTextSelection {
    public func activeCommands(in text: AttributedString) -> Set<RichTextCommand> {
        let selected = Array(attributes(in: text))
        let runs = selected.isEmpty ? [typingAttributes(in: text)] : selected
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
                attributes.swiftUI.font = nil
            case .line(let line):
                attributes[keyPath: line] = isOn ? .single : nil
                switch command {
                case .underline: attributes.appKit.underlineStyle = nil
                case .strikethrough: attributes.appKit.strikethroughStyle = nil
                default: break
                }
            case .clear:
                attributes.inlinePresentationIntent = nil
                attributes.swiftUI.font = nil
                attributes.swiftUI.underlineStyle = nil
                attributes.swiftUI.strikethroughStyle = nil
                attributes.swiftUI.foregroundColor = nil
                attributes.swiftUI.backgroundColor = nil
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
