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

// --- [MODELS] --------------------------------------------------------------------------

public struct EditorMetrics: Equatable, Hashable, Sendable {
    public static let standard = Self()

    public var richTextMinimumHeight: CGFloat
    public var richTextFloorHeight: CGFloat
    public var commandButtonWidth: CGFloat
    public var commandButtonHeight: CGFloat
    public var textContainerHorizontalInset: CGFloat
    public var textContainerVerticalInset: CGFloat
    public var gutterMinimumWidth: CGFloat
    public var gutterHorizontalPadding: CGFloat
    public var gutterDiffMarkerWidth: CGFloat
    public var gutterBreakpointDiameter: CGFloat
    public var blockquoteBarWidth: CGFloat

    public var textContainerInset: CGSize { CGSize(width: textContainerHorizontalInset, height: textContainerVerticalInset) }

    public init(
        richTextMinimumHeight: CGFloat = 140, richTextFloorHeight: CGFloat = 64, commandButtonWidth: CGFloat = 26, commandButtonHeight: CGFloat = 24, textContainerHorizontalInset: CGFloat = 8,
        textContainerVerticalInset: CGFloat = 8, gutterMinimumWidth: CGFloat = 38, gutterHorizontalPadding: CGFloat = 20, gutterDiffMarkerWidth: CGFloat = 3, gutterBreakpointDiameter: CGFloat = 6,
        blockquoteBarWidth: CGFloat = 3
    ) {
        self.richTextMinimumHeight = richTextMinimumHeight.isFinite && richTextMinimumHeight > 0 ? richTextMinimumHeight : 140
        self.richTextFloorHeight = richTextFloorHeight.isFinite && richTextFloorHeight > 0 ? richTextFloorHeight : 64
        self.commandButtonWidth = commandButtonWidth.isFinite && commandButtonWidth > 0 ? commandButtonWidth : 26
        self.commandButtonHeight = commandButtonHeight.isFinite && commandButtonHeight > 0 ? commandButtonHeight : 24
        self.textContainerHorizontalInset = textContainerHorizontalInset.isFinite && textContainerHorizontalInset >= 0 ? textContainerHorizontalInset : 8
        self.textContainerVerticalInset = textContainerVerticalInset.isFinite && textContainerVerticalInset >= 0 ? textContainerVerticalInset : 8
        self.gutterMinimumWidth = gutterMinimumWidth.isFinite && gutterMinimumWidth > 0 ? gutterMinimumWidth : 38
        self.gutterHorizontalPadding = gutterHorizontalPadding.isFinite && gutterHorizontalPadding >= 0 ? gutterHorizontalPadding : 20
        self.gutterDiffMarkerWidth = gutterDiffMarkerWidth.isFinite && gutterDiffMarkerWidth > 0 ? gutterDiffMarkerWidth : 3
        self.gutterBreakpointDiameter = gutterBreakpointDiameter.isFinite && gutterBreakpointDiameter > 0 ? gutterBreakpointDiameter : 6
        self.blockquoteBarWidth = blockquoteBarWidth.isFinite && blockquoteBarWidth > 0 ? blockquoteBarWidth : 3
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

    fileprivate func nsRanges(in text: AttributedString) -> [NSRange] {
        switch indices(in: text) {
        case .insertionPoint(let index): return [NSRange(index..<index, in: text)]
        case .ranges(let set):
            let converted = set.ranges.map { range in NSRange(range, in: text) }
            return converted.isEmpty ? [NSRange(location: 0, length: 0)] : converted
        }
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

extension EditorSession {
    var activeRichTextCommands: Set<RichTextCommand> {
        switch document.content {
        case .source: []
        case .attributed(let text): richTextSelection(in: text).activeCommands(in: text)
        }
    }

    fileprivate func richTextSelection(in text: AttributedString) -> AttributedTextSelection {
        let ranges = selectedRanges.compactMap { range in range.length > 0 ? Range(range, in: text) : nil }
        switch ranges.first {
        case nil:
            let offset = selectedRanges.first?.location ?? 0
            let point = Range(NSRange(location: offset, length: 0), in: text)?.lowerBound ?? text.endIndex
            return AttributedTextSelection(insertionPoint: point, typingAttributes: position.typing)
        case .some: return AttributedTextSelection(ranges: RangeSet(ranges))
        }
    }

    func apply(_ command: RichTextCommand) {
        switch document.content {
        case .source: break
        case .attributed(var text):
            var selection = richTextSelection(in: text)
            text.apply(command, in: &selection)
            switch selection.indices(in: text) {
            case .insertionPoint: position.typing = selection.typingAttributes(in: text)
            case .ranges:
                document.commit(
                    .attributed(text), selection: position, in: self, at: document.revision, version: document.version, actionName: String(localized: command.label),
                    attributedRanges: selectedRanges)
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct RichTextEditor: View {
    private enum Storage {
        case binding(text: Binding<AttributedString>, selection: Binding<AttributedTextSelection>?)
        case session(EditorSession)
    }

    private let title: LocalizedStringResource
    private let storage: Storage
    private let formattingBar: Visibility
    private let commands: [RichTextCommand]
    private let requestedMinimumHeight: CGFloat?
    private let prompt: Text?

    @Environment(\.theme) private var theme
    @Environment(\.editorMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isEditorFocused: Bool
    @FocusState private var focusedCommand: RichTextCommand?
    @State private var localSelection = AttributedTextSelection()

    public init(
        _ title: LocalizedStringResource, text: Binding<AttributedString>, selection: Binding<AttributedTextSelection>? = nil, prompt: Text? = nil, formattingBar: Visibility = .automatic,
        commands: [RichTextCommand] = RichTextCommand.allCases, minimumHeight: CGFloat? = nil
    ) {
        self.title = title
        storage = .binding(text: text, selection: selection)
        self.prompt = prompt
        self.formattingBar = formattingBar
        self.commands = commands
        requestedMinimumHeight = minimumHeight
    }

    public init(
        _ title: LocalizedStringResource, session: EditorSession, prompt: Text? = nil, formattingBar: Visibility = .automatic, commands: [RichTextCommand] = RichTextCommand.allCases,
        minimumHeight: CGFloat? = nil
    ) {
        self.title = title
        storage = .session(session)
        self.prompt = prompt
        self.formattingBar = formattingBar
        self.commands = commands
        requestedMinimumHeight = minimumHeight
    }

    private var minimumHeight: CGFloat { requestedMinimumHeight.flatMap { value in value.isFinite ? max(metrics.richTextFloorHeight, value) : nil } ?? metrics.richTextMinimumHeight }

    private var attributedTextBinding: Binding<AttributedString> {
        switch storage {
        case .binding(let text, _): text
        case .session(let session):
            Binding(
                get: {
                    switch session.document.content {
                    case .attributed(let text): text
                    case .source(let source): AttributedString(source)
                    }
                },
                set: { updated in
                    let ranges = localSelection.nsRanges(in: updated)
                    let position = session.position.selecting(ranges, in: String(updated.characters))
                    session.document.commit(.attributed(updated), selection: position, in: session, at: session.document.revision, version: session.document.version)
                })
        }
    }

    private var selectionBinding: Binding<AttributedTextSelection> {
        switch storage {
        case .binding(_, let explicit?): explicit
        case .binding(_, nil): $localSelection
        case .session(let session):
            Binding(
                get: {
                    let text = attributedTextBinding.wrappedValue
                    return session.richTextSelection(in: text)
                },
                set: { updated in
                    localSelection = updated
                    let text = attributedTextBinding.wrappedValue
                    var next = session.position.selecting(updated.nsRanges(in: text), in: String(text.characters))
                    next.typing = updated.typingAttributes(in: text)
                    session.position = next
                })
        }
    }

    private var activeCommands: Set<RichTextCommand> {
        switch storage {
        case .binding(let text, let explicit): (explicit?.wrappedValue ?? localSelection).activeCommands(in: text.wrappedValue)
        case .session(let session): session.activeRichTextCommands
        }
    }

    private var isDisabledBar: Bool {
        switch storage {
        case .binding: !isEnabled
        case .session(let session): !isEnabled || session.document.hasActiveInput
        }
    }

    private func apply(_ command: RichTextCommand) {
        switch storage {
        case .binding(let text, let explicit):
            var copy = text.wrappedValue
            var selection = explicit?.wrappedValue ?? localSelection
            copy.apply(command, in: &selection)
            text.wrappedValue = copy
            switch explicit {
            case let binding?: binding.wrappedValue = selection
            case nil: localSelection = selection
            }
        case .session(let session): session.apply(command)
        }
    }

    public var body: some View {
        let textBinding = attributedTextBinding
        let isEmpty = textBinding.wrappedValue.characters.isEmpty
        return VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch formattingBar {
            case .automatic, .visible: commandBar
            case .hidden: EmptyView()
            }

            TextEditor(text: textBinding, selection: selectionBinding).scrollContentBackground(.hidden).font(theme.typography.body).focused($isEditorFocused).frame(minHeight: minimumHeight).overlay(
                alignment: .topLeading
            ) { (isEmpty ? prompt : nil).map { prompt in prompt.foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.xs).allowsHitTesting(false).accessibilityHidden(true) } }
            .background {
                switch formattingBar {
                case .hidden: hiddenShortcutBridge
                case .automatic, .visible: EmptyView()
                }
            }.modifier(FieldChromeModifier(isFocused: isEditorFocused)).accessibilityLabel(Text(title))
        }.windowFocusScope()
    }

    private var hiddenShortcutBridge: some View {
        let active = isEditorFocused && !isDisabledBar
        return ZStack {
            ForEach(commands.filter { $0.shortcut != nil }, id: \.self) { command in
                Button {
                    apply(command)
                } label: {
                    EmptyView()
                }.buttonStyle(.plain).focusable(false).keyboardShortcut(active ? command.shortcut : nil)
            }
        }.frame(width: 0, height: 0).opacity(0).allowsHitTesting(false).accessibilityHidden(true)
    }

    private var commandBar: some View {
        let shape = theme.surfaceShape(.control)
        let active = activeCommands
        return HStack(spacing: theme.spacing.xxs) {
            ForEach(commands, id: \.self) { command in
                let isActive = active.contains(command)
                Button {
                    apply(command)
                } label: {
                    Image(systemName: command.symbolName).font(theme.typography.callout).foregroundStyle(theme.colors[isActive ? .accent : .primary]).frame(
                        width: metrics.commandButtonWidth, height: metrics.commandButtonHeight
                    ).surface(isActive ? .selection(strength: .selected) : .opaque(.canvas), in: shape)
                }.buttonStyle(.plain).focused($focusedCommand, equals: command).focusEffectDisabled().focusVisibleRing(isFocused: focusedCommand == command).accessibilityLabel(Text(command.label))
                    .accessibilityAddTraits(isActive ? .isSelected : []).keyboardShortcut(isEditorFocused || focusedCommand != nil ? command.shortcut : nil)
            }
            Spacer(minLength: 0)
        }.padding(theme.spacing.xxs).surface(.control(), in: shape).disabled(isDisabledBar)
    }
}
