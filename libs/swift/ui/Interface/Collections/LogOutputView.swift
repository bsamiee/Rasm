internal import AppKit
public import Foundation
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

    public init(id: ID, text: String, level: Level = .standardOutput, timestamp: Date? = nil) {
        self.id = id
        self.text = text
        self.level = level
        self.timestamp = timestamp
    }
}

@MainActor private final class LogOutputCache<ID: Hashable & Sendable> {
    struct FormatKey: Equatable {
        let locale: Locale
        let calendar: Calendar
        let timeZone: TimeZone
    }

    struct FilterKey: Equatable {
        let query: String
        let locale: Locale
    }

    private var cachedFormat: (key: FormatKey, style: Date.FormatStyle)?
    private var cachedFilter: (instance: UUID, key: FilterKey, lines: [LogOutputLine<ID>], matcherEmpty: Bool, matches: [LogOutputLine<ID>]?)?

    func timeFormat(locale: Locale, calendar: Calendar, timeZone: TimeZone) -> Date.FormatStyle {
        let key = FormatKey(locale: locale, calendar: calendar, timeZone: timeZone)
        switch cachedFormat {
        case let hit? where hit.key == key: return hit.style
        default:
            let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone).hour().minute().second()
            cachedFormat = (key, style)
            return style
        }
    }

    func resolve(instance: UUID, lines: [LogOutputLine<ID>], query: String, locale: Locale) -> (isEmpty: Bool, matches: [LogOutputLine<ID>]?) {
        let key = FilterKey(query: query, locale: locale)
        switch cachedFilter {
        case let hit? where hit.key == key && (hit.instance == instance || hit.lines == lines):
            return (hit.matcherEmpty, hit.matches)
        case let hit? where hit.key == key && !hit.matcherEmpty && lines.count > hit.lines.count && lines.prefix(hit.lines.count).elementsEqual(hit.lines):
            let search = SearchMatcher(query, locale: locale)
            let appended = lines.dropFirst(hit.lines.count).filter { line in search.score(title: line.text) != nil }
            let combined = (hit.matches ?? []) + appended
            cachedFilter = (instance, key, lines, false, combined)
            return (false, combined)
        default:
            let search = SearchMatcher(query, locale: locale)
            let matches = search.isEmpty ? nil : lines.filter { line in search.score(title: line.text) != nil }
            cachedFilter = (instance, key, lines, search.isEmpty, matches)
            return (search.isEmpty, matches)
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct LogOutputView<ID: Hashable & Sendable>: View {
    // --- [STATE]

    private let lines: [LogOutputLine<ID>]
    private let instanceToken = UUID()
    private let title: LocalizedStringResource
    private let maxFittedHeight: CGFloat?
    private let wrapsLines: Bool
    private let isExpanded: Binding<Bool>?

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone

    @State private var localExpanded = true
    @State private var query: String?
    @State private var followsTail = true
    @State private var scrollPosition = ScrollPosition(idType: ID.self, edge: .bottom)
    @State private var contentHeight: CGFloat?
    @State private var firstVisible: ID?
    @State private var unfilteredTop: ID?
    @State private var cache = LogOutputCache<ID>()

    public init(
        _ lines: [LogOutputLine<ID>], title: LocalizedStringResource? = nil, maxFittedHeight: CGFloat? = PanelMetrics.standard.fallbackHeight, wrapsLines: Bool = true, isExpanded: Binding<Bool>? = nil
    ) {
        self.lines = lines
        self.title = title ?? LocalizedStringResource("Output", bundle: .module)
        self.maxFittedHeight = maxFittedHeight.flatMap { height in height.isFinite && height > 0 ? height : nil }
        self.wrapsLines = wrapsLines
        self.isExpanded = isExpanded
    }

    // --- [BODY]

    public var body: some View {
        let expansion = isExpanded ?? $localExpanded
        let timeFormat = cache.timeFormat(locale: locale, calendar: calendar, timeZone: timeZone)
        let axes: Axis.Set = wrapsLines ? .vertical : [.vertical, .horizontal]
        let shape = theme.surfaceShape(.control)
        let filtered = cache.resolve(instance: instanceToken, lines: lines, query: query ?? "", locale: locale)
        let isSearchEmpty = filtered.isEmpty
        let matches = filtered.matches
        let visible = matches ?? lines
        let notice: LocalizedStringResource? =
            switch (lines.first, visible.first) {
            case (nil, _): LocalizedStringResource("Waiting for output…", bundle: .module)
            case (_?, nil): LocalizedStringResource("No matches", bundle: .module)
            case (_?, _?): nil
            }

        DisclosureGroup(isExpanded: expansion) {
            VStack(alignment: .leading, spacing: theme.spacing.xs) {
                query.map { text in
                    HStack(spacing: theme.spacing.sm) {
                        FieldControl(
                            .search,
                            mode: .search(
                                Binding(
                                    get: { query ?? "" },
                                    set: { updated in
                                        switch (isSearchEmpty, SearchMatcher(updated, locale: locale).isEmpty) {
                                        case (true, false): unfilteredTop = firstVisible
                                        default: break
                                        }
                                        query = query.map { _ in updated }
                                    })), chrome: .glass)
                        text.isEmpty ? nil : tally(visible.count)
                        Button(.dismiss, systemImage: "xmark") { query = nil }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }

                ScrollView(axes) {
                    LazyVStack(alignment: .leading, spacing: theme.spacing.xxs) {
                        notice.map { Text($0).foregroundStyle(theme.colors.secondary) }
                        ForEach(visible) { line in
                            HStack(alignment: .firstTextBaseline, spacing: theme.spacing.sm) {
                                line.timestamp.map { date in Text(verbatim: date.formatted(timeFormat)).monospacedDigit().foregroundStyle(theme.colors.muted) }
                                Text(verbatim: line.text).foregroundStyle(theme.colors[line.level.role]).fixedSize(horizontal: !wrapsLines, vertical: true)
                            }
                        }
                    }.scrollTargetLayout().textSelection(.enabled).font(theme.typography.code).padding(theme.spacing.sm).frame(maxWidth: .infinity, alignment: .leading).onGeometryChange(
                        for: CGFloat?.self
                    ) { [maxFittedHeight] proxy in
                        maxFittedHeight.map { min($0, proxy.size.height) }
                    } action: { height in
                        contentHeight = height
                    }
                }.scrollEdgeEffectStyle(.soft, for: wrapsLines ? .vertical : .all).concentricScrollIndicators(edges: wrapsLines ? .vertical : .all).scrollBounceBehavior(.basedOnSize, axes: axes)
                    .scrollPosition($scrollPosition).defaultScrollAnchor(.bottom, for: .initialOffset).frame(maxHeight: maxFittedHeight.map { min($0, contentHeight ?? $0) })
                    .onScrollTargetVisibilityChange(idType: ID.self) { ids in firstVisible = ids.first }.background(theme.colors.canvas, in: shape).hairlineBorder(theme.colors.borderSubtle, in: shape)
                    .onScrollPhaseChange { previous, phase, context in
                        followsTail =
                            switch (matches, phase) {
                            case (nil, .tracking), (nil, .interacting), (nil, .decelerating): false
                            case (nil, .idle) where previous != .animating: context.geometry.isNear(.bottom, within: 0.01)
                            case (_?, _), (nil, .idle), (nil, .animating): followsTail
                            }
                    }.onChange(of: followsTail && matches == nil ? lines.last : nil) { _, tail in
                        switch tail {
                        case .some: scrollPosition.scrollTo(edge: .bottom)
                        case nil: break
                        }
                    }.onChange(of: isSearchEmpty) { _, isUnfiltered in
                        switch (isUnfiltered, followsTail, unfilteredTop) {
                        case (true, true, _): scrollPosition.scrollTo(edge: .bottom)
                        case (true, false, let position?): scrollPosition.scrollTo(id: position, anchor: .top)
                        case (true, false, nil): scrollPosition.scrollTo(edge: .top)
                        case (false, _, _): scrollPosition.scrollTo(edge: .top)
                        }
                    }
            }
        } label: {
            HStack(spacing: theme.spacing.sm) {
                Label(title, systemImage: "terminal")
                Spacer(minLength: 0)
                tally(lines.count).accessibilityLabel(Text("\(lines.count) lines", bundle: .module))
                Group {
                    (!followsTail && isSearchEmpty)
                        ? Button(LocalizedStringResource("Follow output", bundle: .module), systemImage: "arrow.down.to.line") {
                            followsTail = true
                            scrollPosition.scrollTo(edge: .bottom)
                        }.help(Text("Follow output", bundle: .module)) : nil
                    Button(.find, systemImage: "magnifyingglass") { (query, expansion.wrappedValue) = query == nil ? ("", true) : (nil, expansion.wrappedValue) }.keyboardShortcut("f").help(
                        Text(.find))
                    Button(LocalizedStringResource("Copy All", bundle: .module), systemImage: "doc.on.doc") {
                        let transcript = lines.map { line in line.timestamp.map { date in "\(date.formatted(timeFormat)) \(line.text)" } ?? line.text }.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(transcript, forType: .string)
                    }.help(Text("Copy All", bundle: .module))
                }.labelStyle(.iconOnly).buttonStyle(.borderless).disabled(lines.isEmpty)
            }
        }
    }

    private func tally(_ count: Int) -> Text { Text(count, format: .number).font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors.secondary) }
}
