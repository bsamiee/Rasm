import AppKit
public import Foundation
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct TerminalOutputLine<ID: Hashable & Sendable>: Identifiable, Sendable {
    public enum Kind: Sendable {
        case standardOutput
        case standardError
        case system
    }

    public let id: ID
    public let text: String
    public let kind: Kind
    public let timestamp: Date?

    public init(id: ID, text: String, kind: Kind = .standardOutput, timestamp: Date? = nil) {
        self.id = id
        self.text = text
        self.kind = kind
        self.timestamp = timestamp
    }
}

private struct TerminalReportAppearance: Equatable {
    let font: Font.Resolved
    let primary: Color.Resolved
    let destructive: Color.Resolved
    let secondary: Color.Resolved

    init(in environment: EnvironmentValues) {
        let theme = environment.interfaceTheme
        font = theme.typography.code.resolve(in: environment.fontResolutionContext)
        primary = theme.colors.primary.resolve(in: environment)
        destructive = theme.colors[.destructive].resolve(in: environment)
        secondary = theme.colors.secondary.resolve(in: environment)
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

private final class TerminalReportController: NSViewController {
    // --- [CONTENT]
    private var installedText: NSAttributedString?

    func install(_ text: NSAttributedString) {
        guard installedText !== text, let scroll = view as? NSScrollView, let editor = scroll.documentView as? NSTextView else { return }
        let content = editor.textContentStorage
        let storage = if let content { content.textStorage } else { unsafe editor.textStorage }
        guard let storage else { return }
        let update = {
            guard self.installedText != nil else {
                storage.setAttributedString(text)
                return
            }
            storage.beginEditing()
            unsafe text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
                storage.setAttributes(attributes, range: range)
            }
            storage.endEditing()
        }
        if let content {
            content.performEditingTransaction(update)
        } else {
            update()
        }
        installedText = text
    }

    // --- [FIND]
    override func viewDidAppear() {
        super.viewDidAppear()
        guard let scroll = view as? NSScrollView, let editor = scroll.documentView as? NSTextView,
            let window = unsafe scroll.window, window.makeFirstResponder(editor), window.firstResponder === editor
        else { return }
        let find = NSMenuItem()
        find.tag = NSTextFinder.Action.showFindInterface.rawValue
        editor.performTextFinderAction(find)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct TerminalOutput<ID: Hashable & Sendable>: View {
    // --- [CONFIGURATION]
    private let lines: [TerminalOutputLine<ID>]
    private let title: Text
    private let maxHeight: CGFloat
    private let wrapsLines: Bool
    private let expansion: Binding<Bool>?

    @Environment(\.interfaceTheme) private var theme
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @State private var expanded = true
    @State private var position = ScrollPosition(edge: .bottom)
    @State private var phase = ScrollPhase.idle
    @State private var report: TerminalOutputReport<ID>?

    private var timestampFormat: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour().minute().second()
    }

    public init(
        _ lines: [TerminalOutputLine<ID>],
        title: Text? = nil,
        maxHeight: CGFloat = 200,
        wrapsLines: Bool = true,
        isExpanded: Binding<Bool>? = nil,
    ) {
        self.lines = lines
        self.title = title ?? Text("Output", bundle: .module)
        self.maxHeight = maxHeight
        self.wrapsLines = wrapsLines
        expansion = isExpanded
    }

    // --- [PRESENTATION]
    public var body: some View {
        DisclosureGroup(isExpanded: expansion ?? $expanded) {
            ScrollView(wrapsLines ? .vertical : [.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 1) {
                    if lines.isEmpty {
                        Text("Waiting for output…", bundle: .module)
                            .foregroundStyle(theme.colors.secondary)
                    }
                    ForEach(lines) { line in output(line) }
                }
                .textSelection(.enabled)
                .font(theme.typography.code)
                .padding(theme.metrics.contentPadding ?? 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: maxHeight)
            .defaultScrollAnchor(.bottomLeading, for: .initialOffset)
            .defaultScrollAnchor(.topLeading, for: .alignment)
            .scrollPosition($position)
            .onScrollGeometryChange(for: Bool.self, of: isNearBottom) { _, isNearBottom in
                resumeFollowing(nearBottom: isNearBottom)
            }
            .onScrollPhaseChange { _, next, context in
                phase = next
                switch next {
                    case .interacting, .decelerating:
                        if position.edge == .bottom { position.isPositionedByUser = true }
                    case .idle:
                        resumeFollowing(nearBottom: isNearBottom(context.geometry))
                    case .tracking, .animating:
                        break
                }
            }
            .onDisappear { phase = .idle }
            .background(theme.colors.canvas)
        } label: {
            HStack {
                Label {
                    title
                } icon: {
                    Image(systemName: "terminal")
                }
                Spacer()
                Text(lines.count, format: .number)
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.secondary)
                    .accessibilityLabel(Text("\(lines.count) lines", bundle: .module))
                Button(LocalizedStringResource("Find", bundle: .module), systemImage: "magnifyingglass") {
                    report = TerminalOutputReport(lines, format: timestampFormat, wrapsLines: wrapsLines)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(lines.isEmpty)
                .popover(item: $report) { snapshot in
                    snapshot
                }
            }
        }
    }

    // --- [SCROLLING]
    private func isNearBottom(_ geometry: ScrollGeometry) -> Bool {
        let visible = geometry.visibleRect
        return visible.height > 0 && geometry.contentSize.height - visible.maxY <= pixelLength
    }

    private func resumeFollowing(nearBottom: Bool) {
        if phase == .idle, nearBottom, position.isPositionedByUser {
            position.scrollTo(edge: .bottom)
        }
    }

    // --- [LINES]
    private func output(_ line: TerminalOutputLine<ID>) -> some View {
        HStack(alignment: .firstTextBaseline) {
            if let timestamp = line.timestamp {
                Text(verbatim: timestamp.formatted(timestampFormat))
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.secondary)
            }
            Text(verbatim: line.text)
                .foregroundStyle(theme.colors[colorRole(for: line.kind)])
                .fixedSize(horizontal: !wrapsLines, vertical: true)
        }
    }

    private func colorRole(for kind: TerminalOutputLine<ID>.Kind) -> InterfacePalette.Role {
        switch kind {
            case .standardOutput: .primary
            case .standardError: .destructive
            case .system: .secondary
        }
    }
}

private struct TerminalOutputReport<ID: Hashable & Sendable>: Identifiable, View {
    // --- [SNAPSHOT]
    nonisolated let id = UUID()
    private let lines: [TerminalOutputLine<ID>]
    private let format: Date.FormatStyle
    private let wrapsLines: Bool

    @Environment(\.self) private var environment
    @State private var document: NSAttributedString?

    init(_ lines: [TerminalOutputLine<ID>], format: Date.FormatStyle, wrapsLines: Bool) {
        self.lines = lines
        self.format = format
        self.wrapsLines = wrapsLines
    }

    // --- [PRESENTATION]
    var body: some View {
        let appearance = TerminalReportAppearance(in: environment)
        VStack(alignment: .trailing) {
            if let document {
                TerminalReportDocument(text: document, wrapsLines: wrapsLines)
                Button(LocalizedStringResource("Copy All", bundle: .module)) {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    if !pasteboard.setString(document.string, forType: .string) { NSSound.beep() }
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding()
        .frame(minWidth: 400, idealWidth: 640, minHeight: 280, idealHeight: 440)
        .task(id: appearance) {
            let text = await Self.prepare(
                lines,
                format: format,
                font: appearance.font,
                primary: NSColor(Color(appearance.primary)),
                destructive: NSColor(Color(appearance.destructive)),
                secondary: NSColor(Color(appearance.secondary)),
            )
            if !Task.isCancelled { document = text }
        }
    }

    // --- [TEXT]
    @concurrent
    private nonisolated static func prepare(
        _ lines: [TerminalOutputLine<ID>],
        format: Date.FormatStyle,
        font: Font.Resolved,
        primary: NSColor,
        destructive: NSColor,
        secondary: NSColor,
    ) async -> sending NSAttributedString? {
        let text = NSMutableAttributedString()
        let nativeFont = font.ctFont as NSFont
        let lineBreak = NSAttributedString(string: "\n", attributes: [.font: nativeFont])
        let primaryAttributes: [NSAttributedString.Key: Any] = [.font: nativeFont, .foregroundColor: primary]
        let errorAttributes: [NSAttributedString.Key: Any] = [.font: nativeFont, .foregroundColor: destructive]
        let secondaryAttributes: [NSAttributedString.Key: Any] = [.font: nativeFont, .foregroundColor: secondary]
        for (index, line) in lines.enumerated() {
            if Task.isCancelled { return nil }
            if index > 0 { text.append(lineBreak) }
            if let timestamp = line.timestamp {
                text.append(NSAttributedString(string: timestamp.formatted(format) + " ", attributes: secondaryAttributes))
            }
            let attributes =
                switch line.kind {
                    case .standardOutput: primaryAttributes
                    case .standardError: errorAttributes
                    case .system: secondaryAttributes
                }
            text.append(NSAttributedString(string: line.text, attributes: attributes))
        }
        return NSAttributedString(attributedString: text)
    }
}

@MainActor private struct TerminalReportDocument: NSViewControllerRepresentable {
    let text: NSAttributedString
    let wrapsLines: Bool

    func makeNSViewController(context: Context) -> TerminalReportController {
        let controller = TerminalReportController(nibName: nil, bundle: nil)
        let scroll = NSTextView.scrollableDocumentContentTextView()
        controller.view = scroll
        guard let editor = scroll.documentView as? NSTextView else { return controller }
        editor.isEditable = false
        editor.isSelectable = true
        editor.isRichText = false
        editor.usesFindBar = true
        editor.isIncrementalSearchingEnabled = true
        editor.setAccessibilityLabel(String(localized: "Output", bundle: .module, locale: context.environment.locale))
        if !wrapsLines {
            scroll.hasHorizontalScroller = true
            editor.isHorizontallyResizable = true
            editor.autoresizingMask.remove(.width)
            editor.maxSize.width = .greatestFiniteMagnitude
            let container = editor.textLayoutManager?.textContainer ?? (unsafe editor.textContainer)
            container?.widthTracksTextView = false
            container?.containerSize.width = .greatestFiniteMagnitude
        }
        controller.install(text)
        return controller
    }

    func updateNSViewController(_ controller: TerminalReportController, context _: Context) {
        controller.install(text)
    }
}
