internal import AppKit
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

// --- [OPERATIONS] ----------------------------------------------------------------------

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

extension NSMutableAttributedString {
    @MainActor func applyEditorFormatting(font: Font, foreground: NSColor, context: Font.Context) {
        let text = AttributedString(self)
        text.runs.forEach { run in
            let attributes = run.attributes
            let native = attributes.appKit
            let swiftUI = attributes.swiftUI
            let range = NSRange(run.range, in: text)
            let authoredFont = unsafe attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
            let base = swiftUI.font ?? authoredFont.map { Font($0 as CTFont) } ?? font
            let styled = base.formatted(attributes.inlinePresentationIntent ?? []).resolve(in: context).ctFont as NSFont
            addAttribute(.font, value: styled, range: range)
            addAttribute(.foregroundColor, value: swiftUI.foregroundColor.map(NSColor.init) ?? native.foregroundColor ?? foreground, range: range)
            swiftUI.backgroundColor.map { addAttribute(.backgroundColor, value: NSColor($0), range: range) }
            swiftUI.underlineStyle.map { addAttribute(.underlineStyle, value: NSUnderlineStyle($0).rawValue, range: range) }
            swiftUI.strikethroughStyle.map { addAttribute(.strikethroughStyle, value: NSUnderlineStyle($0).rawValue, range: range) }
            ((attributes.inlinePresentationIntent?.contains(.strikethrough) ?? false) ? range : nil).map { range in
                addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: range)
            }
        }
    }
}

extension EditorSession {
    var activeRichTextCommands: Set<RichTextCommand> {
        switch document.content {
        case .source: []
        case .attributed(let text): richTextSelection(in: text).activeCommands(in: text)
        }
    }

    private func richTextSelection(in text: AttributedString) -> AttributedTextSelection {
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
            case .ranges: document.commit(.attributed(text), selection: position, in: self, at: document.revision, actionName: String(localized: command.label))
            }
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct RichTextEditor: View {
    private let title: LocalizedStringResource
    private let session: EditorSession
    private let formattingBar: Visibility
    private let commands: [RichTextCommand]
    private let minimumHeight: CGFloat
    private let prompt: Text?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var focusedCommand: RichTextCommand?
    @State private var isFocused = false

    public init(
        _ title: LocalizedStringResource, session: EditorSession, prompt: Text? = nil, formattingBar: Visibility = .automatic, commands: [RichTextCommand] = RichTextCommand.allCases,
        minimumHeight: CGFloat = 140
    ) {
        self.title = title
        self.session = session
        self.prompt = prompt
        self.formattingBar = formattingBar
        self.commands = commands
        self.minimumHeight = minimumHeight.isFinite ? max(64, minimumHeight) : 140
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            switch formattingBar {
            case .automatic, .visible: commandBar
            case .hidden: EmptyView()
            }

            EditorHost(
                title: title, session: session, presentation: session.presentation, mode: .attributed, configuration: .init(showsLineNumbers: false, wrapsLines: true, highlightsCurrentLine: false),
                onFocusChange: { isFocused = $0 }
            ).frame(minHeight: minimumHeight).overlay(alignment: .topLeading) {
                (session.document.content.string.isEmpty ? prompt : nil).map { prompt in
                    prompt.foregroundStyle(theme.colors.secondary).padding(.horizontal, theme.spacing.xs).allowsHitTesting(false).accessibilityHidden(true)
                }
            }.modifier(FieldChromeModifier(isFocused: isFocused)).accessibilityLabel(Text(title))
        }.windowFocusScope()
    }

    private var commandBar: some View {
        let shape = theme.radii.concentricShape(tier: .control)
        let active = session.activeRichTextCommands
        return HStack(spacing: theme.spacing.xxs) {
            ForEach(commands, id: \.self) { command in
                let isActive = active.contains(command)
                Button {
                    session.apply(command)
                } label: {
                    Image(systemName: command.symbolName).font(theme.typography.callout).foregroundStyle(theme.colors[isActive ? .accent : .primary]).frame(width: 26, height: 24).surface(
                        isActive ? .selection(strength: .selected) : .opaque(.canvas), in: shape)
                }.buttonStyle(.plain).focused($focusedCommand, equals: command).focusEffectDisabled().focusVisibleRing(isFocused: focusedCommand == command).accessibilityLabel(Text(command.label))
                    .accessibilityAddTraits(isActive ? .isSelected : []).keyboardShortcut(isFocused || focusedCommand != nil ? command.shortcut : nil)
            }
            Spacer(minLength: 0)
        }.padding(theme.spacing.xxs).surface(.control(), in: shape).disabled(!isEnabled || session.hasActiveInput)
    }
}
