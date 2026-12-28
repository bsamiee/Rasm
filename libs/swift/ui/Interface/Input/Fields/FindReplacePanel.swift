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
            error =
                switch complete {
                case true: compiled?[case: \.failure]
                case false: .slowPattern(input.pattern, limit: input.limit)
                }
            captures = Mutex(complete && input.options.contains(.regularExpression) ? found : [])
        }

        static func == (lhs: Search, rhs: Search) -> Bool { lhs === rhs || lhs.input == rhs.input && (lhs.error == nil) == (rhs.error == nil) && lhs.matches == rhs.matches }
        func hash(into hasher: inout Hasher) { hasher.combine(input) }
    }

    struct Presentation: Equatable {
        let matches: [NSRange]
        let active: NSRange?
    }

    fileprivate struct ReplacementPlan {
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

    @MainActor public mutating func adoptSharedPattern() { pattern = pattern.isEmpty ? pasteboard?.searchString ?? "" : pattern }

    @MainActor public func sharePattern() { pasteboard?.share(pattern) }

    private var matchOptions: Set<FindOption> { options.subtracting([.wrapAround]) }

    fileprivate var currentSearch: Search? {
        lastSearch.flatMap { search in !pattern.isEmpty && search.input.pattern.hasSameBytes(as: pattern) && search.input.options == matchOptions && search.input.limit == timeLimit ? search : nil }
    }

    public var matches: [NSRange] { currentSearch?.matches ?? [] }
    public var patternError: InterfaceError? { currentSearch?.error }
    public var activeIndex: Int? { currentSearch.flatMap { _ in selectedIndex } }

    func presentation(in text: String, selections: [NSRange]) -> Presentation? {
        currentSearch.flatMap { search in
            let current = options.contains(.inSelection) ? search.input == input(for: text, ranges: selections) : search.input.text.hasSameBytes(as: text)
            return current ? Presentation(matches: search.matches, active: selectedIndex.map { search.matches[$0] }) : nil
        }
    }

    public mutating func search(_ text: String, in ranges: [NSRange]? = nil) { publish(resolve(input(for: text, ranges: ranges))) }

    @concurrent fileprivate func search(_ input: SearchInput) async -> Search? { resolve(input) }

    public mutating func step(by offset: Int) { selectedIndex = RovingFocus.step(in: matches.indices, current: activeIndex, offset: offset, boundary: options.contains(.wrapAround) ? .wrap : .clamp) }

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

    fileprivate func input(for text: String, ranges: [NSRange]?) -> SearchInput {
        let source = text as NSString
        let ranges = (ranges ?? (options.contains(.inSelection) ? [] : nil)).map { ranges in
            let isScalarBoundary: (Int) -> Bool = { offset in offset == source.length || !UTF16.isTrailSurrogate(source.character(at: offset)) }
            return RangeSet(
                ranges.compactMap { range -> Range<Int>? in
                    let valid = (0..<source.length).contains(range.location) && (1...source.length - range.location).contains(range.length)
                    return valid && isScalarBoundary(range.location) && isScalarBoundary(range.upperBound) ? range.location..<range.upperBound : nil
                }
            ).ranges.map(NSRange.init)
        }
        return SearchInput(pattern: pattern, options: matchOptions, text: text, ranges: ranges, limit: timeLimit)
    }

    fileprivate func resolve(_ input: SearchInput) -> Search? {
        switch currentSearch {
        case _ where input.pattern.isEmpty: return input.ranges.map { _ in Search(input) }
        case let cached? where cached.input == input: return cached
        case let previous:
            let compiled: Result<NSRegularExpression, InterfaceError> =
                previous?.expression.map(Result.success)
                ?? Result { () throws(InterfaceError) in
                    let pattern = Self.expressionPattern(for: input)
                    let flags: NSRegularExpression.Options =
                        switch input.options.contains(.caseSensitive) {
                        case true: [.useUnicodeWordBoundaries]
                        case false: [.caseInsensitive, .useUnicodeWordBoundaries]
                        }
                    return try InterfaceError.catching(NSRegularExpression(pattern: pattern, options: flags)) { (failure: any Error) in .invalidPattern(pattern, failure as NSError) }
                }
            return Search(input, compiled: compiled)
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
        let ranges = input.ranges ?? [NSRange(0..<input.text.utf16.count)]
        let clock = ContinuousClock()
        let deadline = clock.now + input.limit
        let batches = Array(
            sequence(state: ranges[...]) { pending -> (found: [NSTextCheckingResult], isComplete: Bool)? in
                pending.first.map { range in
                    let (found, complete) = regex.matches(in: input.text, options: [.withTransparentBounds, .withoutAnchoringBounds], range: range, until: deadline, clock: clock)
                    pending = complete ? pending.dropFirst() : []
                    return (found.filter { $0.range.upperBound <= range.upperBound }, complete)
                }
            })
        return (batches.flatMap(\.found), batches.last?.isComplete ?? true)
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
    @FocusState private var isFindFocused: Bool
    @FocusState private var focusedOption: FindOption?
    @FocusState private var isDismissFocused: Bool

    private var searchInput: FindQuery.SearchInput {
        let ranges = query.options.contains(.inSelection) ? document.session?.selectedRanges : nil
        return query.input(for: document.text, ranges: ranges)
    }

    public var body: some View {
        let input = searchInput
        let version = document.session?.document.version
        let result = query.currentSearch.flatMap { $0.input == input ? $0 : nil }
        let ready = document.session?.document.hasActiveInput != true && result?.error == nil
        let canReplace = ready && result != nil && query.activeIndex != nil
        let canReplaceAll = ready && result?.matches.isEmpty == false
        let announcementKey = AnnouncementKey(pattern: query.pattern, matchCount: result?.matches.count, activeIndex: query.activeIndex, hasError: result?.error != nil)
        return Group {
            switch document {
            case .editable, .session:
                DisclosureGroup(isExpanded: $isReplaceExpanded) {
                    HStack(spacing: metrics.controlSpacing ?? theme.spacing.xs) {
                        TextField(LocalizedStringResource.replace, text: $query.replacement).textFieldStyle(.framed)
                        Button(LocalizedStringResource.replace) { replace(.active, matching: input, version: version) }.disabled(!canReplace)
                        Button(LocalizedStringResource.replaceAll) { replace(.all, matching: input, version: version) }.disabled(!canReplaceAll)
                    }
                } label: {
                    findRow(result)
                }.disclosureGroupStyle(.automatic)
            case .readOnly: findRow(result)
            }
        }.padding(metrics.contentPadding ?? theme.spacing.sm).surface(.panel, in: theme.surfaceShape(.panel)).environment(\.fieldChrome, .inset).onExitCommand(perform: onDismiss).task(id: input) {
            [snapshot = query] in
            let result = await snapshot.search(input)
            switch (searchInput == input, Task.isCancelled) {
            case (true, false): query.publish(result)
            case (false, _), (_, true): ()
            }
        }.onChange(of: announcementKey) { _, _ in
            switch summaryAnnouncement(for: result) {
            case let message? where !query.pattern.isEmpty: AccessibilityNotification.Announcement(message).post()
            default: break
            }
        }.motionAnimation(.snappy, value: isReplaceExpanded)
    }

    private func replace(_ scope: FindQuery.Replacement, matching input: FindQuery.SearchInput, version: EditorDocumentVersion?) {
        let plan = searchInput == input ? query.plan(for: input, replacing: scope) : nil
        switch (plan, document, version) {
        case (let plan?, .editable(let text), _):
            text.wrappedValue = plan.edit.applying(to: input.text)
            query.publish(query.resolve(searchInput), advancing: plan)
        case (let plan?, .session(let session), let version?):
            let action = scope == .all ? String(localized: LocalizedStringResource.replaceAll) : String(localized: LocalizedStringResource.replace)
            switch session.replace(plan.edit, at: version, selectionStart: input.ranges == nil ? .after : .before, actionName: action) {
            case let text?:
                let updated = query.input(for: text, ranges: input.ranges.map { _ in session.selectedRanges })
                query.publish(query.resolve(updated), advancing: plan)
            case nil: ()
            }
        case (nil, _, _), (.some, .readOnly, _), (.some, .session, nil): ()
        }
    }

    private func step(by offset: Int) {
        query.sharePattern()
        query.step(by: offset)
    }

    private func summaryAnnouncement(for result: FindQuery.Search?) -> String? {
        switch (result?.matches.count, result?.error, query.activeIndex) {
        case (nil, _, _): nil
        case (_, let error?, _): error.localizedDescription
        case (0, nil, _): LocalizedStringResource.noMatches.resolved(in: locale)
        case (let count?, nil, let index?): LocalizedStringResource("\(index + 1) of \(count) matches", bundle: .module).resolved(in: locale)
        case (let count?, nil, nil): LocalizedStringResource("\(count) matches", bundle: .module).resolved(in: locale)
        }
    }

    private func findRow(_ result: FindQuery.Search?) -> some View {
        let validation: FieldValidation = result?.error.map { .invalid(Text(verbatim: $0.localizedDescription)) } ?? .valid
        let summary =
            switch (result?.matches.count, result?.error, query.activeIndex) {
            case (nil, _, _): Text(verbatim: "")
            case (_, _?, _): Text(.error)
            case (0, nil, _): Text(.noMatches)
            case (let count?, nil, let index?): Text("\(Text(index + 1, format: .number)) of \(Text(count, format: .number))", bundle: .module)
            case (let count?, nil, nil): Text(count, format: .number)
            }
        let announcement = summaryAnnouncement(for: result) ?? ""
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
            switch document {
            case .session: optionToggle(.inSelection, LocalizedStringResource.findInSelection, systemImage: "selection.pin.in.out")
            case .readOnly, .editable: EmptyView()
            }
            Group {
                Button(LocalizedStringResource.previousMatch, systemImage: "chevron.up") { step(by: -1) }.keyboardShortcut("g", modifiers: [.command, .shift]).help(Text(.previousMatch))
                Button(LocalizedStringResource.nextMatch, systemImage: "chevron.down") { step(by: 1) }.keyboardShortcut("g").help(Text(.nextMatch))
            }.disabled(result?.matches.isEmpty != false)
            Button(.dismiss, systemImage: "xmark", action: onDismiss).buttonStyle(.plain).help(Text(.dismiss)).focused($isDismissFocused).focusEffectDisabled().focusVisibleRing(
                isFocused: isDismissFocused)
        }.labelStyle(.iconOnly)
    }

    private func optionToggle(_ option: FindOption, _ title: LocalizedStringResource, systemImage: String) -> some View {
        let isOn = query.options.contains(option)
        return Button {
            query.options.formSymmetricDifference([option])
        } label: {
            Label(title, systemImage: systemImage).font(theme.typography.caption).foregroundStyle(theme.colors[isOn ? .accent : .secondary]).frame(
                width: metrics.optionButtonSize, height: metrics.optionButtonSize
            ).background(isOn ? theme.colors[.selected].swiftUIColor : .clear, in: theme.surfaceShape(.control))
        }.buttonStyle(.plain).focused($focusedOption, equals: option).focusEffectDisabled().focusVisibleRing(isFocused: focusedOption == option).accessibilityAddTraits(isOn ? .isSelected : []).help(
            Text(title))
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
        let board = NSPasteboard(name: self)
        switch searchString.isEmpty || searchString == self.searchString {
        case true: ()
        case false:
            board.clearContents()
            board.setString(searchString, forType: .string)
        }
    }
}

extension EnvironmentValues { @Entry public var findReplacePanelMetrics = FindReplacePanelMetrics.standard }
