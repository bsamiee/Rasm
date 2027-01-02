internal import Algorithms
public import AppKit
public import CasePaths
internal import Clocks
internal import Color
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import Search
public import SwiftUI
private import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public enum FindOption: String, CaseIterable, Codable, Hashable, Sendable {
    case caseSensitive
    case wholeWord
    case regularExpression
    case wrapAround
    case inSelection

    fileprivate var label: (title: LocalizedStringResource, symbol: String) {
        switch self {
        case .caseSensitive: (.matchCase, "textformat")
        case .wholeWord: (.wholeWord, "character.textbox")
        case .regularExpression: (.regularExpression, "asterisk")
        case .wrapAround: (.wrapAround, "repeat")
        case .inSelection: (.findInSelection, "selection.pin.in.out")
        }
    }
}

public struct FindReplacePanelMetrics: Codable, Hashable, Sendable {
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

@MemberwiseInit(.public) public struct FindQuery: Hashable, Sendable {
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
        let version: EditorDocumentVersion?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.version == rhs.version && lhs.options == rhs.options && lhs.limit == rhs.limit && lhs.ranges == rhs.ranges && lhs.pattern.hasSameBytes(as: rhs.pattern)
                && lhs.text.hasSameBytes(as: rhs.text)
        }
    }

    fileprivate final class Search: Hashable, Sendable {
        let input: SearchInput
        let compiled: Result<NSRegularExpression, InterfaceError>?
        let matches: [NSRange]
        let error: InterfaceError?
        let captures: Mutex<[NSTextCheckingResult]>

        init(_ input: SearchInput, compiled: Result<NSRegularExpression, InterfaceError>? = nil, clock: some Clock<Duration>) {
            self.input = input
            self.compiled = compiled
            let (found, complete) = compiled?.success.map { FindQuery.scan($0, in: input, clock: clock) } ?? ([], true)
            matches = found.map(\.range)
            error = complete ? compiled?.failure : .slowPattern(input.pattern, limit: input.limit)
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

    public var pattern: String = ""
    public var replacement: String = ""
    public var options: Set<FindOption> = [.wrapAround]
    public var timeLimit: Duration = .seconds(1)
    public var pasteboard: NSPasteboard.Name? = .find

    @Init(.ignore) private var lastSearch: Search?
    @Init(.ignore) private var selectedIndex: Int?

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

    public mutating func search(_ text: String, in ranges: [NSRange]? = nil, clock: some Clock<Duration> = ContinuousClock()) { publish(resolve(input(for: text, ranges: ranges), clock: clock)) }
    @concurrent fileprivate func search(_ input: SearchInput, clock: some Clock<Duration>) async -> Search? { resolve(input, clock: clock) }

    public mutating func step(by offset: Int) { selectedIndex = RovingFocus.step(in: matches.indices, current: activeIndex, offset: offset, boundary: options.contains(.wrapAround) ? .wrap : .clamp) }

    func presentation(in text: String, selections: [NSRange]) -> Presentation? {
        currentSearch.flatMap { search in
            let current = search.input.text.hasSameBytes(as: text) && (!options.contains(.inSelection) || search.input.ranges == input(for: text, ranges: selections).ranges)
            return current ? Presentation(matches: search.matches, active: selectedIndex.map { search.matches[$0] }) : nil
        }
    }

    fileprivate func input(for text: String, ranges: [NSRange]?, version: EditorDocumentVersion? = nil) -> SearchInput {
        let source = text as NSString
        let ranges = (ranges ?? (options.contains(.inSelection) ? [] : nil)).map { ranges in
            RangeSet(
                ranges.compactMap { range -> Range<Int>? in
                    let valid = (0..<source.length).contains(range.location) && (1...source.length - range.location).contains(range.length)
                    return valid && source.isScalarBoundary(range.location) && source.isScalarBoundary(range.upperBound) ? range.location..<range.upperBound : nil
                }
            ).ranges.map(NSRange.init)
        }
        return SearchInput(pattern: pattern, options: matchOptions, text: text, ranges: ranges, limit: timeLimit, version: version)
    }

    fileprivate func resolve(_ input: SearchInput, clock: some Clock<Duration>) -> Search? {
        switch currentSearch {
        case _ where input.pattern.isEmpty: return input.ranges.map { _ in Search(input, clock: clock) }
        case let cached? where cached.input == input && cached.error == nil: return cached
        case .some, nil:
            let held = lastSearch.flatMap { search in
                search.input.pattern.hasSameBytes(as: input.pattern) && search.input.options.symmetricDifference(input.options).isSubset(of: [.inSelection]) ? search.compiled : nil
            }
            let compiled: Result<NSRegularExpression, InterfaceError> =
                held
                ?? Result { () throws(InterfaceError) in
                    let pattern = Self.expressionPattern(for: input)
                    let flags: NSRegularExpression.Options = input.options.contains(.caseSensitive) ? [] : .caseInsensitive
                    return try InterfaceError.catching(NSRegularExpression(pattern: pattern, options: flags.union(.useUnicodeWordBoundaries))) { (failure: any Error) in
                        .invalidPattern(pattern, failure as NSError)
                    }
                }
            return Search(input, compiled: compiled, clock: clock)
        }
    }

    fileprivate mutating func publish(_ search: Search?, advancing plan: ReplacementPlan? = nil) {
        let previous = currentSearch
        let anchor = previous.flatMap { search in selectedIndex.map { search.matches[$0].location } }
        lastSearch = search
        switch plan?.lastInsertion.upperBound ?? anchor {
        case _ where search === previous && plan == nil: return
        case let location?:
            let ranges = matches
            let skipped = plan?.replacedInsertionPoint == true ? NSRange(location: location, length: 0) : nil
            let index = ranges.partitioningIndex { $0.location >= location && $0 != skipped }
            let wrapped = options.contains(.wrapAround) ? ranges.indices.first { ranges[$0] != skipped } : nil
            selectedIndex = ranges.indices.contains(index) ? index : wrapped
        case nil: selectedIndex = nil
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
                case .some, nil: wordClass
                }
            }
            return "(?<!\(excluded(pattern.unicodeScalars.first)))\(NSRegularExpression.escapedPattern(for: pattern))(?!\(excluded(pattern.unicodeScalars.last)))"
        }
    }

    private static func scan(_ regex: NSRegularExpression, in input: SearchInput, clock: some Clock<Duration>) -> (found: [NSTextCheckingResult], isComplete: Bool) {
        regex.matches(
            in: input.text, options: [.withTransparentBounds, .withoutAnchoringBounds], ranges: input.ranges ?? [NSRange(0..<input.text.utf16.count)], until: clock.now.advanced(by: input.limit),
            clock: clock)
    }

    // --- [REPLACEMENT]

    @discardableResult public mutating func replace(in text: inout String, scope: Replacement = .active, clock: some Clock<Duration> = ContinuousClock()) -> (count: Int, lastInsertion: NSRange?) {
        let ranges = lastSearch.flatMap { search in
            let prior = search.input
            let sameScope = prior.options.contains(.inSelection) == options.contains(.inSelection)
            return sameScope ? prior.ranges.map { prior.text.hasSameBytes(as: text) ? $0 : [] } : nil
        }
        let input = input(for: text, ranges: ranges)
        publish(resolve(input, clock: clock))
        switch plan(for: input, replacing: scope) {
        case let plan?:
            text = plan.edit.applying(to: text)
            let ranges = input.ranges?.map { plan.edit.translate($0, start: .before) }
            publish(resolve(self.input(for: text, ranges: ranges), clock: clock), advancing: plan)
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
            switch search.compiled?.success {
            case let regex? where input.options.contains(.regularExpression):
                replacements = search.captures.withLock { hits in
                    hits[targets].map { hit in .init(range: hit.range, text: regex.replacementString(for: hit, in: input.text, offset: 0, template: replacement)) }
                }
            case .some, nil: replacements = search.matches[targets].map { .init(range: $0, text: replacement) }
            }
            let source = input.text as NSString
            let edit = EditorSourceEdit(replacements.filter { !source.substring(with: $0.range).hasSameBytes(as: $0.text) })
            return replacements.last.map { last in
                let length = last.text.utf16.count
                let end = edit.translate(NSRange(location: last.range.upperBound, length: 0)).location
                return ReplacementPlan(edit: edit, count: replacements.count, lastInsertion: NSRange(location: end - length, length: length), replacedInsertionPoint: last.range.length == 0)
            }
        case .some, nil: return nil
        }
    }
}

public struct FindReplacePanel: View {
    @CasePathable @dynamicMemberLookup public enum Document: Sendable {
        case readOnly(String)
        case editable(Binding<String>)
        case session(EditorSession)

        @MainActor var text: String {
            switch self {
            case .readOnly(let text): text
            case .editable(let text): text.wrappedValue
            case .session(let session): session.document.text
            }
        }

        @MainActor fileprivate func apply(_ plan: FindQuery.ReplacementPlan, for input: FindQuery.SearchInput, scope: FindQuery.Replacement, locale: Locale) -> Bool {
            switch self {
            case .readOnly: return false
            case .editable(let text):
                let proposal = plan.edit.applying(to: input.text)
                text.wrappedValue = proposal
                return text.wrappedValue.hasSameBytes(as: proposal)
            case .session(let session):
                return input.version.flatMap { version in
                    session.replace(
                        plan.edit, at: version, selectionStart: input.ranges == nil ? .after : .before, actionName: (scope == .all ? LocalizedStringResource.replaceAll : .replace).resolved(in: locale)
                    )
                }?.hasSameBytes(as: session.document.text) == true
            }
        }
    }

    private struct Request {
        let id = UUID()
        let query: FindQuery
        let input: FindQuery.SearchInput
        let scope: FindQuery.Replacement
    }

    private struct Announcement: Equatable {
        let pattern: String
        let message: String?
    }

    @Binding private var query: FindQuery

    private let document: Document
    private let options: [FindOption]
    private let symbols: [FindOption: SystemSymbol]
    private let shortcuts: (previous: KeyboardShortcut?, next: KeyboardShortcut?)
    private let onDismiss: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.continuousClock) private var clock
    @Environment(\.findReplacePanelMetrics) private var metrics
    @Environment(\.locale) private var locale

    @State private var isReplaceExpanded: Bool
    @State private var request: Request?
    @State private var written: (input: FindQuery.SearchInput, plan: FindQuery.ReplacementPlan)?

    @FocusState private var isFindFocused: Bool
    @FocusState private var isDismissFocused: Bool

    public init(
        query: Binding<FindQuery>, document: Document, options: [FindOption] = FindOption.allCases, showsReplacement: Bool = false, symbols: [FindOption: SystemSymbol] = [:],
        shortcuts: (previous: KeyboardShortcut?, next: KeyboardShortcut?) = (KeyboardShortcut("g", modifiers: [.command, .shift]), KeyboardShortcut("g")), onDismiss: @escaping @MainActor () -> Void
    ) {
        (self.symbols, self.shortcuts) = (symbols, shortcuts)
        (_query, self.document, self.onDismiss) = (query, document, onDismiss)
        self.options = options.uniqued().filter { $0 != .inSelection || document.session != nil }
        _isReplaceExpanded = State(initialValue: showsReplacement)
    }

    private var isComposing: Bool { document.session?.document.hasActiveInput ?? NSTextInputContext.isComposing }

    private var searchInput: FindQuery.SearchInput {
        let ranges = query.options.contains(.inSelection) ? document.session?.selectedRanges : nil
        return query.input(for: document.text, ranges: ranges, version: document.session?.document.version)
    }

    public var body: some View {
        let input = searchInput
        let result = query.currentSearch.flatMap { $0.input == input ? $0 : nil }
        let ready = request == nil && document.session?.document.hasActiveInput != true && result?.error == nil
        let canReplace = ready && result != nil && query.activeIndex != nil
        let canReplaceAll = ready && result?.matches.isEmpty == false
        let (summary, announcement) = summary(for: result)
        let row = findRow(result, summary: summary, announcement: announcement ?? "")
        let announcementKey = Announcement(pattern: query.pattern, message: announcement)
        return Group {
            switch document {
            case .editable, .session:
                DisclosureGroup(isExpanded: $isReplaceExpanded) {
                    HStack(spacing: metrics.controlSpacing ?? theme.spacing.xs) {
                        TextField(LocalizedStringResource.replace, text: $query.replacement).textFieldStyle(.framed)
                        Button(LocalizedStringResource.replace) { request = Request(query: query, input: input, scope: .active) }.disabled(!canReplace)
                        Button(LocalizedStringResource.replaceAll) { request = Request(query: query, input: input, scope: .all) }.disabled(!canReplaceAll)
                    }
                } label: {
                    row
                }.disclosureGroupStyle(.automatic)
            case .readOnly: row
            }
        }.padding(metrics.contentPadding ?? theme.spacing.sm).surface(theme.field.panelSurface, in: theme.surfaceShape(.panel)).environment(\.fieldChrome, theme.field.compactChrome).onExitCommand(
            perform: onDismiss
        ).task(id: input) { [snapshot = query] in
            let result = await snapshot.search(input, clock: clock.timeline)
            let isCurrent = searchInput == input && !Task.isCancelled
            let plan = isCurrent ? written.take().flatMap { $0.input == input ? $0.plan : nil } : nil
            var next = query
            next.publish(result, advancing: plan)
            $query.commit(isCurrent ? next : query)
        }.background {
            request.map { held in
                SwiftUI.Color.clear.task(id: held.id) {
                    let plan = await held.query.planned(for: held.input, replacing: held.scope)
                    let completed = request?.id == held.id && !Task.isCancelled ? request.take() : nil
                    write(completed.flatMap { _ in plan }, for: held)
                }
            }
        }.onChange(of: input) { _, current in request = request.flatMap { $0.input == current ? $0 : nil } }.onDisappear { (request, written) = (nil, nil) }.onChange(of: announcementKey) {
            let message = query.pattern.isEmpty ? nil : announcement
            message.map { AccessibilityNotification.Announcement($0) }?.post()
        }.motionAnimation(.snappy, value: isReplaceExpanded)
    }

    private func write(_ proposed: FindQuery.ReplacementPlan?, for request: Request) {
        let isCurrent = !isComposing && searchInput == request.input && query.activeIndex == request.query.activeIndex && query.replacement.hasSameBytes(as: request.query.replacement)
        switch proposed {
        case _ where !isCurrent || document.is(\.readOnly): return
        case let plan? where plan.edit.isEmpty: query.publish(query.currentSearch, advancing: plan)
        case let plan?: written = document.apply(plan, for: request.input, scope: request.scope, locale: locale) ? (searchInput, plan) : nil
        case nil: return
        }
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
            }.onFieldKey([.return], phases: .down) { press in
                switch press.heldModifiers {
                case let modifiers where modifiers.isEmpty: step(by: 1)
                case .shift: step(by: -1)
                default: return false
                }
                return true
            }
            summary.font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors[validation.traits.role ?? .secondary]).frame(minWidth: metrics.summaryMinWidth, alignment: .trailing)
                .accessibilityLabel(Text(.matchCount)).accessibilityValue(Text(verbatim: announcement))
            ForEach(options, id: \.self) { option in
                let (title, symbol) = option.label
                Toggle(isOn: $query.options[contains: option]) {
                    Label {
                        Text(title)
                    } icon: {
                        (symbols[option] ?? SystemSymbol(symbol)).resolved.image
                    }.font(theme.typography.caption).frame(width: metrics.optionButtonSize, height: metrics.optionButtonSize)
                }.toggleStyle(ControlToggleStyle.icon).help(Text(title))
            }
            Group {
                Button(LocalizedStringResource.previousMatch, systemImage: theme.symbols.up.name) { step(by: -1) }.keyboardShortcut(shortcuts.previous).help(Text(.previousMatch))
                Button(LocalizedStringResource.nextMatch, systemImage: theme.symbols.down.name) { step(by: 1) }.keyboardShortcut(shortcuts.next).help(Text(.nextMatch))
            }.disabled(result?.matches.isEmpty != false)
            Button(.dismiss, systemImage: theme.symbols.close.name, action: onDismiss).buttonStyle(.plain).help(Text(.dismiss)).focused($isDismissFocused).focusEffectDisabled().focusVisibleRing(
                isFocused: isDismissFocused)
        }.labelStyle(.iconOnly)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSPasteboard.Name {
    @MainActor fileprivate var searchString: String? { NSPasteboard(name: self).string(forType: .string) }

    @MainActor func share(_ searchString: String) {
        let change: String? = searchString.isEmpty || self.searchString?.hasSameBytes(as: searchString) == true ? nil : searchString
        let write = change.map { value in { NSPasteboard(name: self).replaceText(value) } }
        _ = write?()
    }
}

extension EnvironmentValues { @Entry public var findReplacePanelMetrics = FindReplacePanelMetrics() }
