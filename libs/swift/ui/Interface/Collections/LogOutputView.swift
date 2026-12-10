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
    private let maxFittedHeight: CGFloat?
    private let scrollIndicators: ScrollIndicatorVisibility
    private let wrapsLines: Bool
    private let externalExpansion: Binding<Bool>?

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    @State private var localExpanded = true
    @State private var isFindPresented = false
    @State private var findQuery = ""
    @State private var scrollPosition = ScrollPosition(idType: ID.self, edge: .bottom)
    @State private var contentHeight: CGFloat?
    @State private var followsOutput = true
    @State private var matcher = SearchMatcher("")

    public init(
        _ lines: [LogOutputLine<ID>],
        title: Text? = nil,
        maxFittedHeight: CGFloat? = 240,
        scrollIndicators: ScrollIndicatorVisibility = .automatic,
        wrapsLines: Bool = true,
        isExpanded: Binding<Bool>? = nil,
    ) {
        self.lines = lines
        self.title = title ?? Text("Output", bundle: .module)
        self.maxFittedHeight = maxFittedHeight.flatMap { height in height.isFinite && height > 0 ? height : nil }
        self.scrollIndicators = scrollIndicators
        self.wrapsLines = wrapsLines
        self.externalExpansion = isExpanded
    }

    private var timestampFormat: Date.FormatStyle {
        Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour().minute().second()
    }

    public var body: some View {
        let expansionBinding = externalExpansion ?? $localExpanded
        let visibleLines = matchedLines
        let axes: Axis.Set = wrapsLines ? .vertical : [.vertical, .horizontal]

        DisclosureGroup(isExpanded: expansionBinding) {
            VStack(alignment: .leading, spacing: theme.spacing.xs) {
                if isFindPresented {
                    findBar(matchCount: visibleLines.count)
                }

                ScrollView(axes) {
                    LazyVStack(alignment: .leading, spacing: theme.spacing.xxs) {
                        if visibleLines.isEmpty {
                            Text(lines.isEmpty ? LocalizedStringResource("Waiting for output…", bundle: .module) : LocalizedStringResource("No matches", bundle: .module))
                                .foregroundStyle(theme.colors.secondary)
                        } else {
                            ForEach(visibleLines) { line in
                                lineRow(line)
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .textSelection(.enabled)
                    .font(theme.typography.code)
                    .padding(theme.spacing.sm)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat?.self) { [maxFittedHeight] proxy in
                        maxFittedHeight.map { min($0, proxy.size.height) }
                    } action: { height in
                        contentHeight = height
                    }
                }
                .scrollIndicators(scrollIndicators)
                .scrollBounceBehavior(.basedOnSize, axes: axes)
                .scrollPosition($scrollPosition)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .frame(maxHeight: maxFittedHeight.map { min($0, contentHeight ?? $0) })
                .background(theme.colors.canvas, in: theme.radii.concentricShape(tier: .control))
                .hairlineBorder(theme.colors.borderSubtle, in: theme.radii.concentricShape(tier: .control))
                .onScrollPhaseChange { previous, phase, context in
                    guard matcher.isEmpty else { return }
                    switch phase {
                        case .tracking, .interacting, .decelerating: followsOutput = false
                        case .idle where previous != .animating:
                            followsOutput = context.geometry.isNear(.bottom, within: 0.01)
                        case .idle, .animating:
                            break
                    }
                }
                .onChange(of: lines.last) {
                    if followsOutput, matcher.isEmpty { scrollPosition.scrollTo(edge: .bottom) }
                }
            }
        } label: {
            headerRow
        }
        .onChange(of: findQuery, initial: true) {
            matcher = SearchMatcher(findQuery, locale: locale)
            if matcher.isEmpty, followsOutput { scrollPosition.scrollTo(edge: .bottom) }
        }
        .onChange(of: locale) { matcher = SearchMatcher(findQuery, locale: locale) }
        .onChange(of: isFindPresented) { _, presented in
            if !presented { findQuery = "" }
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
                if isFindPresented { (externalExpansion ?? $localExpanded).wrappedValue = true }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .disabled(lines.isEmpty)
            .keyboardShortcut("f", modifiers: .command)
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
