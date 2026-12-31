internal import Algorithms
public import AppKit
internal import CasePathsCore
internal import Color
internal import Encoding
public import Foundation
internal import Search
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum FindOption: String, Codable, Hashable, Sendable {
    case caseSensitive
    case wholeWord
    case regularExpression
    case wrapAround
    case inSelection
}

public struct FindReplacePanelMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var summaryMinWidth: CGFloat
    public var optionButtonSize: CGFloat
    public var contentPadding: CGFloat?
    public var controlSpacing: CGFloat?

    public init(summaryMinWidth: CGFloat = 52, optionButtonSize: CGFloat = 22, contentPadding: CGFloat? = nil, controlSpacing: CGFloat? = nil) {
        self.summaryMinWidth = summaryMinWidth.nonnegativeFinite ?? 52
        self.optionButtonSize = optionButtonSize.positiveFinite ?? 22
        self.contentPadding = contentPadding.flatMap(\.nonnegativeFinite)
        self.controlSpacing = controlSpacing.flatMap(\.nonnegativeFinite)
    }
}

public struct FindQuery: Hashable, Sendable {
    public enum Replacement: Hashable, Sendable {
        case active
        case all
    }

    fileprivate struct SearchInput: Hashable, Sendable {
        let pattern: String
        let options: Set<FindOption>
        let text: String
        let ranges: [NSRange]?
        let limit: Duration

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.options == rhs.options && lhs.limit == rhs.limit && lhs.ranges == rhs.ranges && lhs.pattern.hasSameBytes(as: rhs.pattern) && lhs.text.hasSameBytes(as: rhs.text)
        }
    }

    fileprivate final class Search: Hashable, Sendable {
        let input: SearchInput
        let expression: NSRegularExpression?
        let matches: [NSRange]
        let error: InterfaceError?
        let captures: Mutex<[NSTextCheckingResult]>

        init(_ input: SearchInput, compiled: Result<NSRegularExpression, InterfaceError>? = nil) {
            self.input = input
            expression = compiled?[case: \.success]
            let (found, complete) = expression.map { FindQuery.scan($0, in: input) } ?? ([], true)
            matches = found.map(\.range)
            error = complete ? compiled?[case: \.failure] : .slowPattern(input.pattern, limit: input.limit)
            captures = Mutex(complete && input.options.contains(.regularExpression) ? found : [])
        }

        static func == (lhs: Search, rhs: Search) -> Bool { lhs === rhs || lhs.input == rhs.input && (lhs.error == nil) == (rhs.error == nil) && lhs.matches == rhs.matches }
        func hash(into hasher: inout Hasher) { hasher.combine(input) }
    }

    struct Presentation: Equatable {
        let matches: [NSRange]
        let active: NSRange?
    }

    fileprivate struct ReplacementPlan: Sendable {
        let edit: EditorSourceEdit
        let count: Int
        let lastInsertion: NSRange
        let replacedInsertionPoint: Bool
    }

    public var pattern: String
    public var replacement: String
    public var options: Set<FindOption>
    public var timeLimit: Duration
    public var pasteboard: NSPasteboard.Name?

    private var lastSearch: Search?
    private var selectedIndex: Int?

    public init(pattern: String = "", replacement: String = "", options: Set<FindOption> = [.wrapAround], timeLimit: Duration = .seconds(1), pasteboard: NSPasteboard.Name? = .find) {
        self.pattern = pattern
        self.replacement = replacement
        self.options = options
        self.timeLimit = timeLimit
        self.pasteboard = pasteboard
    }

    public var matches: [NSRange] { currentSearch?.matches ?? [] }
    public var patternError: InterfaceError? { currentSearch?.error }
    public var activeIndex: Int? { currentSearch.flatMap { _ in selectedIndex } }

    fileprivate var currentSearch: Search? {
        lastSearch.flatMap { search in !pattern.isEmpty && search.input.pattern.hasSameBytes(as: pattern) && search.input.options == matchOptions && search.input.limit == timeLimit ? search : nil }
    }

    private var matchOptions: Set<FindOption> { options.subtracting([.wrapAround]) }

    // --- [PASTEBOARD]

    @MainActor public mutating func adoptSharedPattern() { pattern = pattern.isEmpty ? pasteboard?.searchString ?? "" : pattern }
    @MainActor public func sharePattern() { pasteboard?.share(pattern) }

    // --- [SEARCH]

    public mutating func search(_ text: String, in ranges: [NSRange]? = nil) { publish(resolve(input(for: text, ranges: ranges))) }
    @concurrent fileprivate func search(_ input: SearchInput) async -> Search? { resolve(input) }

    public mutating func step(by offset: Int) { selectedIndex = RovingFocus.step(in: matches.indices, current: activeIndex, offset: offset, boundary: options.contains(.wrapAround) ? .wrap : .clamp) }

    func presentation(in text: String, selections: [NSRange]) -> Presentation? {
        currentSearch.flatMap { search in
            let current = search.input.text.hasSameBytes(as: text) && (!options.contains(.inSelection) || search.input.ranges == input(for: text, ranges: selections).ranges)
            return current ? Presentation(matches: search.matches, active: selectedIndex.map { search.matches[$0] }) : nil
        }
    }

    fileprivate func input(for text: String, ranges: [NSRange]?) -> SearchInput {
        let source = text as NSString
        let ranges = (ranges ?? (options.contains(.inSelection) ? [] : nil)).map { ranges in
            RangeSet(
                ranges.compactMap { range -> Range<Int>? in
                    let valid = (0..<source.length).contains(range.location) && (1...source.length - range.location).contains(range.length)
                    return valid && source.isScalarBoundary(range.location) && source.isScalarBoundary(range.upperBound) ? range.location..<range.upperBound : nil
                }
            ).ranges.map(NSRange.init)
        }
        return SearchInput(pattern: pattern, options: matchOptions, text: text, ranges: ranges, limit: timeLimit)
    }

    fileprivate func resolve(_ input: SearchInput) -> Search? {
        switch currentSearch {
        case _ where input.pattern.isEmpty: return input.ranges.map { _ in Search(input) }
        case let cached? where cached.input == input: return cached
        default:
            let held = lastSearch.flatMap { search in search.input.pattern.hasSameBytes(as: input.pattern) && search.input.options == input.options ? search.expression : nil }
            let compiled: Result<NSRegularExpression, InterfaceError> =
                held.map(Result.success)
                ?? Result { () throws(InterfaceError) in
                    let pattern = Self.expressionPattern(for: input)
                    let flags: NSRegularExpression.Options = input.options.contains(.caseSensitive) ? [] : .caseInsensitive
                    return try InterfaceError.catching(NSRegularExpression(pattern: pattern, options: flags.union(.useUnicodeWordBoundaries))) { (failure: any Error) in
                        .invalidPattern(pattern, failure as NSError)
                    }
                }
            return Search(input, compiled: compiled)
        }
    }

    fileprivate mutating func publish(_ search: Search?, advancing plan: ReplacementPlan? = nil) {
        let previous = currentSearch
        let anchor = previous.flatMap { search in selectedIndex.map { search.matches[$0].location } }
        let keepSelection = search === previous && plan == nil
        lastSearch = search
        switch keepSelection ? nil : plan?.lastInsertion.upperBound ?? anchor {
        case let location?:
            let ranges = matches
            let skipped = plan?.replacedInsertionPoint == true ? NSRange(location: location, length: 0) : nil
            let index = ranges.partitioningIndex { $0.location >= location && $0 != skipped }
            selectedIndex = ranges.indices.contains(index) ? index : options.contains(.wrapAround) ? ranges.indices.first { ranges[$0] != skipped } : nil
        case nil: selectedIndex = keepSelection ? selectedIndex : nil
        }
    }

    private static func expressionPattern(for input: SearchInput) -> String {
        let pattern = input.pattern
        switch (input.options.contains(.regularExpression), input.options.contains(.wholeWord)) {
        case (true, false): return pattern
        case (true, true): return #"\b(?:\#(pattern))\b"#
        case (false, false): return NSRegularExpression.escapedPattern(for: pattern)
        case (false, true):
            let wordClass = #"[\p{L}\p{N}\p{Pc}\p{Mn}\p{Mc}]"#
            let isWordScalar: (Unicode.Scalar) -> Bool = { scalar in
                let properties = scalar.properties
                return properties.isAlphabetic || properties.numericType != nil || properties.generalCategory == .connectorPunctuation || properties.generalCategory == .nonspacingMark
                    || properties.generalCategory == .spacingMark
            }
            func excluded(_ edge: Unicode.Scalar?) -> String {
                switch edge {
                case let scalar? where !isWordScalar(scalar) && !scalar.properties.isWhitespace: "(?:\(wordClass)|\(NSRegularExpression.escapedPattern(for: String(scalar))))"
                default: wordClass
                }
            }
            return "(?<!\(excluded(pattern.unicodeScalars.first)))\(NSRegularExpression.escapedPattern(for: pattern))(?!\(excluded(pattern.unicodeScalars.last)))"
        }
    }

    private static func scan(_ regex: NSRegularExpression, in input: SearchInput) -> (found: [NSTextCheckingResult], isComplete: Bool) {
        let clock = ContinuousClock()
        return regex.matches(
            in: input.text, options: [.withTransparentBounds, .withoutAnchoringBounds], ranges: input.ranges ?? [NSRange(0..<input.text.utf16.count)], until: clock.now.advanced(by: input.limit),
            clock: clock)
    }

    // --- [REPLACEMENT]

    @discardableResult public mutating func replace(in text: inout String, scope: Replacement = .active) -> (count: Int, lastInsertion: NSRange?) {
        let ranges = lastSearch.flatMap { search in
            let prior = search.input
            let sameScope = prior.options.contains(.inSelection) == options.contains(.inSelection)
            return sameScope ? prior.ranges.map { prior.text.hasSameBytes(as: text) ? $0 : [] } : nil
        }
        let input = input(for: text, ranges: ranges)
        publish(resolve(input))
        switch plan(for: input, replacing: scope) {
        case let plan?:
            text = plan.edit.applying(to: text)
            let ranges = input.ranges?.map { plan.edit.translate($0, start: .before) }
            publish(resolve(self.input(for: text, ranges: ranges)), advancing: plan)
            return (plan.count, plan.lastInsertion)
        case nil: return (0, nil)
        }
    }

    @concurrent fileprivate func planned(for input: SearchInput, replacing scope: Replacement) async -> ReplacementPlan? { plan(for: input, replacing: scope) }

    fileprivate func plan(for input: SearchInput, replacing scope: Replacement) -> ReplacementPlan? {
        switch currentSearch {
        case let search? where search.input == input && search.error == nil:
            let targets =
                switch scope {
                case .active: selectedIndex.map { $0..<($0 + 1) } ?? 0..<0
                case .all: search.matches.indices
                }
            let replacements: [EditorSourceEdit.Replacement]
            switch search.expression {
            case let regex? where input.options.contains(.regularExpression):
                replacements = search.captures.withLock { hits in
                    hits[targets].map { hit in .init(range: hit.range, text: regex.replacementString(for: hit, in: input.text, offset: 0, template: replacement)) }
                }
            default: replacements = search.matches[targets].map { .init(range: $0, text: replacement) }
            }
            let source = input.text as NSString
            let edit = EditorSourceEdit(replacements.filter { !source.substring(with: $0.range).hasSameBytes(as: $0.text) })
            return replacements.last.map { last in
                let length = last.text.utf16.count
                let end = edit.translate(NSRange(location: last.range.upperBound, length: 0)).location
                return ReplacementPlan(edit: edit, count: replacements.count, lastInsertion: NSRange(location: end - length, length: length), replacedInsertionPoint: last.range.length == 0)
            }
        default: return nil
        }
    }
}

public struct FindReplacePanel: View {
    @MainActor private enum Document {
        case readOnly(String)
        case editable(Binding<String>)
        case session(EditorSession)

        var text: String {
            switch self {
            case .readOnly(let text): text
            case .editable(let text): text.wrappedValue
            case .session(let session): session.document.text
            }
        }

        var session: EditorSession? {
            switch self {
            case .session(let session): session
            case .readOnly, .editable: nil
            }
        }
    }

    private struct Request {
        let id = UUID()
        let query: FindQuery
        let input: FindQuery.SearchInput
        let version: EditorDocumentVersion?
        let scope: FindQuery.Replacement
    }

    private struct AnnouncementKey: Equatable {
        let pattern: String
        let matchCount: Int?
        let activeIndex: Int?
        let hasError: Bool
    }

    @Binding private var query: FindQuery

    private let document: Document
    private let onDismiss: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.findReplacePanelMetrics) private var metrics
    @Environment(\.locale) private var locale

    @State private var isReplaceExpanded = true
    @State private var request: Request?
    @State private var written: (text: String, plan: FindQuery.ReplacementPlan)?

    @FocusState private var isFindFocused: Bool
    @FocusState private var isDismissFocused: Bool

    private init(query: Binding<FindQuery>, document: Document, onDismiss: @escaping @MainActor () -> Void) { (_query, self.document, self.onDismiss) = (query, document, onDismiss) }

    private var isComposing: Bool { document.session?.document.hasActiveInput ?? NSTextInputContext.isComposing }

    private var searchInput: FindQuery.SearchInput {
        let ranges = query.options.contains(.inSelection) ? document.session?.selectedRanges : nil
        return query.input(for: document.text, ranges: ranges)
    }

    public var body: some View {
        let input = searchInput
        let result = query.currentSearch.flatMap { $0.input == input ? $0 : nil }
        let ready = request == nil && document.session?.document.hasActiveInput != true && result?.error == nil
        let canReplace = ready && result != nil && query.activeIndex != nil
        let canReplaceAll = ready && result?.matches.isEmpty == false
        let (summary, announcement) = summary(for: result)
        let row = findRow(result, summary: summary, announcement: announcement ?? "")
        let announcementKey = AnnouncementKey(pattern: query.pattern, matchCount: result?.matches.count, activeIndex: query.activeIndex, hasError: result?.error != nil)
        return Group {
            switch document {
            case .editable, .session:
                DisclosureGroup(isExpanded: $isReplaceExpanded) {
                    HStack(spacing: metrics.controlSpacing ?? theme.spacing.xs) {
                        TextField(LocalizedStringResource.replace, text: $query.replacement).textFieldStyle(.framed)
                        Button(LocalizedStringResource.replace) { request = Request(query: query, input: input, version: document.session?.document.version, scope: .active) }.disabled(!canReplace)
                        Button(LocalizedStringResource.replaceAll) { request = Request(query: query, input: input, version: document.session?.document.version, scope: .all) }.disabled(!canReplaceAll)
                    }
                } label: {
                    row
                }.disclosureGroupStyle(.automatic)
            case .readOnly: row
            }
        }.padding(metrics.contentPadding ?? theme.spacing.sm).surface(.panel, in: theme.surfaceShape(.panel)).environment(\.fieldChrome, .inset).onExitCommand(perform: onDismiss).task(id: input) {
            [snapshot = query] in
            let result = await snapshot.search(input)
            let publish: (() -> Void)? =
                Task.isCancelled || searchInput != input
                ? nil
                : {
                    query.publish(result, advancing: written.flatMap { edit in edit.text.hasSameBytes(as: input.text) ? edit.plan : nil })
                    written = nil
                }
            publish?()
        }.task(id: request?.id) {
            let held = request
            let plan = await held?.query.planned(for: held?.input ?? input, replacing: held?.scope ?? .active)
            let isCurrent = !Task.isCancelled && request?.id == held?.id
            (isCurrent ? held : nil).map { held in
                request = nil
                plan.map { plan in write(plan, for: held) }
            }
        }.onDisappear { request = nil }.onChange(of: announcementKey) { (query.pattern.isEmpty ? nil : announcement).map { message in AccessibilityNotification.Announcement(message).post() } }
            .motionAnimation(.snappy, value: isReplaceExpanded)
    }

    private func write(_ plan: FindQuery.ReplacementPlan, for request: Request) {
        let isCurrent = !isComposing && searchInput == request.input && query.activeIndex == request.query.activeIndex && query.replacement.hasSameBytes(as: request.query.replacement)
        let proposal = plan.edit.applying(to: request.input.text)
        let accepted: String? =
            switch (isCurrent && !plan.edit.isEmpty ? document : nil, request.version) {
            case (.editable(let text)?, _):
                {
                    text.wrappedValue = proposal
                    return text.wrappedValue
                }()
            case (.session(let session)?, let version?):
                session.replace(
                    plan.edit, at: version, selectionStart: request.input.ranges == nil ? .after : .before,
                    actionName: (request.scope == .all ? LocalizedStringResource.replaceAll : .replace).resolved(in: locale))
            case (.readOnly?, _), (.session?, nil), (nil, _): nil
            }
        written = accepted.flatMap { text in text.hasSameBytes(as: proposal) ? (text, plan) : nil }
        let advance: (() -> Void)? = isCurrent && plan.edit.isEmpty ? { query.publish(query.currentSearch, advancing: plan) } : nil
        advance?()
    }

    private func step(by offset: Int) {
        query.sharePattern()
        query.step(by: offset)
    }

    private func summary(for result: FindQuery.Search?) -> (Text, String?) {
        switch (result?.matches.count, result?.error, query.activeIndex) {
        case (nil, _, _): (Text(verbatim: ""), nil)
        case (_, let error?, _): (Text(.error), error.localizedDescription)
        case (0, nil, _): (Text(.noMatches), LocalizedStringResource.noMatches.resolved(in: locale))
        case (let count?, nil, let index?):
            (
                Text("\(Text(index + 1, format: .number)) of \(Text(count, format: .number))", bundle: .module),
                LocalizedStringResource("\(index + 1) of \(count) matches", bundle: .module).resolved(in: locale)
            )
        case (let count?, nil, nil): (Text(count, format: .number), LocalizedStringResource("\(count) matches", bundle: .module).resolved(in: locale))
        }
    }

    private func findRow(_ result: FindQuery.Search?, summary: Text, announcement: String) -> some View {
        let validation: FieldValidation = result?.error.map { .invalid(Text(verbatim: $0.localizedDescription)) } ?? .valid
        return HStack(spacing: metrics.controlSpacing ?? theme.spacing.xs) {
            SearchField(LocalizedStringResource.find, text: $query.pattern, clearsOnEscape: false).fieldValidation(validation).focused($isFindFocused).onAppear {
                query.adoptSharedPattern()
                isFindFocused = true
            }.onFieldKey([.return]) { press in
                step(by: press.modifiers.contains(.shift) ? -1 : 1)
                return true
            }
            summary.font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors[validation.traits.role ?? .secondary]).frame(minWidth: metrics.summaryMinWidth, alignment: .trailing)
                .accessibilityLabel(Text(.matchCount)).accessibilityValue(Text(verbatim: announcement))
            optionToggle(.caseSensitive, LocalizedStringResource.matchCase, systemImage: "textformat")
            optionToggle(.wholeWord, LocalizedStringResource.wholeWord, systemImage: "character.textbox")
            optionToggle(.regularExpression, LocalizedStringResource.regularExpression, systemImage: "asterisk")
            optionToggle(.wrapAround, LocalizedStringResource.wrapAround, systemImage: "repeat")
            document.session.map { _ in optionToggle(.inSelection, LocalizedStringResource.findInSelection, systemImage: "selection.pin.in.out") }
            Group {
                Button(LocalizedStringResource.previousMatch, systemImage: "chevron.up") { step(by: -1) }.keyboardShortcut("g", modifiers: [.command, .shift]).help(Text(.previousMatch))
                Button(LocalizedStringResource.nextMatch, systemImage: "chevron.down") { step(by: 1) }.keyboardShortcut("g").help(Text(.nextMatch))
            }.disabled(result?.matches.isEmpty != false)
            Button(.dismiss, systemImage: "xmark", action: onDismiss).buttonStyle(.plain).help(Text(.dismiss)).focused($isDismissFocused).focusEffectDisabled().focusVisibleRing(
                isFocused: isDismissFocused)
        }.labelStyle(.iconOnly)
    }

    private func optionToggle(_ option: FindOption, _ title: LocalizedStringResource, systemImage: String) -> some View {
        Toggle(isOn: $query.options[contains: option]) {
            Label(title, systemImage: systemImage).font(theme.typography.caption).frame(width: metrics.optionButtonSize, height: metrics.optionButtonSize)
        }.toggleStyle(.control(.icon)).help(Text(title))
    }
}

extension FindReplacePanel {
    public init(query: Binding<FindQuery>, text: Binding<String>, onDismiss: @escaping @MainActor () -> Void) { self.init(query: query, document: .editable(text), onDismiss: onDismiss) }
    public init(query: Binding<FindQuery>, text: String, onDismiss: @escaping @MainActor () -> Void) { self.init(query: query, document: .readOnly(text), onDismiss: onDismiss) }
    public init(query: Binding<FindQuery>, session: EditorSession, onDismiss: @escaping @MainActor () -> Void) { self.init(query: query, document: .session(session), onDismiss: onDismiss) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSPasteboard.Name {
    @MainActor fileprivate var searchString: String? { NSPasteboard(name: self).string(forType: .string) }

    @MainActor func share(_ searchString: String) {
        let isNew = !searchString.isEmpty && self.searchString?.hasSameBytes(as: searchString) != true
        _ = (isNew ? NSPasteboard(name: self) : nil)?.replaceText(searchString)
    }
}

extension EnvironmentValues { @Entry public var findReplacePanelMetrics = FindReplacePanelMetrics.standard }
