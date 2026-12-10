internal import AppKit
internal import Appearance
public import Foundation
internal import Interaction
internal import Search
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct LogOutputLine<ID: Hashable & Sendable>: Identifiable, Equatable, Sendable {
    public enum Level: Hashable, CaseIterable, Sendable {
        case standardOutput
        case standardError
        case system

        var role: Palette.Role {
            switch self {
                case .standardOutput: .primary
                case .standardError: .destructive
                case .system: .secondary
            }
        }
    }

    public let id: ID
    public let text: String
    public let level: Level
    public let timestamp: Date?

    public init(
        id: ID,
        text: String,
        level: Level = .standardOutput,
        timestamp: Date? = nil,
    ) {
        self.id = id
        self.text = text
        self.level = level
        self.timestamp = timestamp
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct LogOutputView<ID: Hashable & Sendable>: View {
    private let lines: [LogOutputLine<ID>]
    private let title: Text
    private let maxHeight: CGFloat
    private let wrapsLines: Bool
    private let externalExpansion: Binding<Bool>?

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    @State private var localExpanded = true
    @State private var isFindPresented = false
    @State private var findQuery = ""
    @State private var scrollToken = ScrollToken()

    public init(
        _ lines: [LogOutputLine<ID>],
        title: Text? = nil,
        maxHeight: CGFloat = 240,
        wrapsLines: Bool = true,
        isExpanded: Binding<Bool>? = nil,
    ) {
        self.lines = lines
        self.title = title ?? Text("Output", bundle: .module)
        self.maxHeight = maxHeight.isFinite && maxHeight > 0 ? maxHeight : 240
        self.wrapsLines = wrapsLines
        self.externalExpansion = isExpanded
    }

    private var timestampFormat: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour().minute().second()
    }

    public var body: some View {
        let expansionBinding = externalExpansion ?? $localExpanded
        let visibleLines = matchedLines

        DisclosureGroup(isExpanded: expansionBinding) {
            VStack(alignment: .leading, spacing: theme.spacing.xs) {
                if isFindPresented {
                    findBar(matchCount: visibleLines.count)
                }

                ScrollHost(
                    style: ScrollViewportStyle(
                        scrollerChrome: .overlayNoSlot,
                        elasticity: .clamped,
                        sizing: .fitted(maxHeight: maxHeight),
                        axes: wrapsLines ? .vertical : [.vertical, .horizontal],
                    ),
                    token: scrollToken,
                ) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if visibleLines.isEmpty {
                            Text(lines.isEmpty ? LocalizedStringResource("Waiting for output…", bundle: .module) : LocalizedStringResource("No matches", bundle: .module))
                                .foregroundStyle(theme.colors.secondary)
                        } else {
                            ForEach(visibleLines) { line in
                                lineRow(line)
                            }
                        }
                    }
                    .textSelection(.enabled)
                    .font(theme.typography.code)
                    .padding(theme.spacing.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: maxHeight)
                .background(theme.colors.canvas, in: theme.radii.concentricShape(tier: .control))
                .hairlineBorder(theme.colors.borderSubtle, in: theme.radii.concentricShape(tier: .control))
                .findNavigator(isPresented: $isFindPresented)
                .onChange(of: lines.count) { _, _ in
                    scrollToken.scrollTo(.bottom)
                }
            }
        } label: {
            headerRow
        }
    }

    private var headerRow: some View {
        HStack(spacing: theme.spacing.sm) {
            Label {
                title
            } icon: {
                Image(systemName: "terminal")
            }
            Spacer(minLength: 0)
            Text(lines.count, format: .number)
                .font(theme.typography.caption)
                .monospacedDigit()
                .foregroundStyle(theme.colors.secondary)
                .accessibilityLabel(Text("\(lines.count) lines", bundle: .module))
            Button(.find, systemImage: "magnifyingglass") {
                isFindPresented.toggle()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .disabled(lines.isEmpty)
            .help(Text(.find))
            Button(LocalizedStringResource("Copy All", bundle: .module), systemImage: "doc.on.doc") {
                copyAllLines()
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .disabled(lines.isEmpty)
            .help(Text("Copy All", bundle: .module))
        }
    }

    private func findBar(matchCount: Int) -> some View {
        HStack(spacing: theme.spacing.sm) {
            FieldControl(
                .search,
                text: $findQuery,
                mode: .search(prompt: Text(.search), showsClearButton: true),
                chrome: .glass,
            )
            if !findQuery.isEmpty {
                Text(matchCount, format: .number)
                    .font(theme.typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.secondary)
            }
            Button(.dismiss, systemImage: "xmark") {
                findQuery = ""
                isFindPresented = false
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
        }
    }

    private var matchedLines: [LogOutputLine<ID>] {
        let matcher = SearchMatcher(findQuery, locale: locale)
        guard !matcher.isEmpty else { return lines }
        return lines.filter { line in matcher.score(title: line.text) != nil }
    }

    private func lineRow(_ line: LogOutputLine<ID>) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
            if let timestamp = line.timestamp {
                Text(verbatim: timestamp.formatted(timestampFormat))
                    .monospacedDigit()
                    .foregroundStyle(theme.colors.muted)
            }
            Text(verbatim: line.text)
                .foregroundStyle(theme.colors[line.level.role])
                .fixedSize(horizontal: !wrapsLines, vertical: true)
        }
    }

    private func copyAllLines() {
        let joined = lines.map { line in
            line.timestamp.map { timestamp in "\(timestamp.formatted(timestampFormat)) \(line.text)" } ?? line.text
        }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(joined, forType: .string)
    }
}
