internal import Algorithms
public import AppKit
internal import CasePathsCore
internal import Color
internal import Encoding
public import Foundation
internal import Search
public import SwiftUI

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
            lhs.options == rhs.options && lhs.limit == rhs.limit && lhs.ranges == rhs.ranges && lhs.pattern.utf8.elementsEqual(rhs.pattern.utf8) && lhs.text.hasSameBytes(as: rhs.text)
        }
    }

    fileprivate struct Search: Hashable, Sendable {
        let input: SearchInput
        let expression: NSRegularExpression?
        let matches: [NSRange]
        let error: InterfaceError?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.input == rhs.input }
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
        lastSearch.flatMap { search in !pattern.isEmpty && search.input.pattern.utf8.elementsEqual(pattern.utf8) && search.input.options == matchOptions ? search : nil }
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

    public mutating func step(by offset: Int) {
        let indices = Array(matches.indices)
        selectedIndex = RovingFocus.step(in: indices, current: activeIndex, offset: offset, boundary: options.contains(.wrapAround) ? .wrap : .clamp)
    }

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
        switch input.pattern {
        case "": return input.ranges.map { _ in Search(input: input, expression: nil, matches: [], error: nil) }
        default:
            let previous = currentSearch
            switch previous {
            case let cached? where cached.input == input: return cached
            case .some, nil:
                let compiled: Result<NSRegularExpression, InterfaceError> =
                    previous?.expression.map(Result.success)
                    ?? Result { () throws(InterfaceError) in
                        let body = input.options.contains(.regularExpression) ? input.pattern : NSRegularExpression.escapedPattern(for: input.pattern)
                        let bounded = input.options.contains(.wholeWord) ? Self.wholeWordPattern(for: input.pattern, body: body, isRegularExpression: input.options.contains(.regularExpression)) : body
                        let regexOptions: NSRegularExpression.Options = input.options.contains(.caseSensitive) ? [.useUnicodeWordBoundaries] : [.caseInsensitive, .useUnicodeWordBoundaries]
                        return try InterfaceError.catching(NSRegularExpression(pattern: bounded, options: regexOptions)) { (failure: any Error) in .invalidPattern(bounded, failure as NSError) }
                    }
                let (found, isComplete) = compiled[case: \.success].map { regex in scan(regex, in: input) } ?? ([], true)
                return Search(
                    input: input, expression: compiled[case: \.success], matches: found.map(\.range),
                    error: compiled[case: \.failure] ?? (isComplete ? nil : .slowPattern(input.pattern, limit: input.limit)))
            }
        }
    }

    private static func wholeWordPattern(for pattern: String, body: String, isRegularExpression: Bool) -> String {
        switch isRegularExpression {
        case true: return #"\b(?:\#(body))\b"#
        case false:
            let wordClass = #"[\p{L}\p{N}\p{Pc}\p{Mn}\p{Mc}]"#
            let isWordScalar: (Unicode.Scalar) -> Bool = { scalar in
                let properties = scalar.properties
                return properties.isAlphabetic || properties.numericType != nil || properties.generalCategory == .connectorPunctuation || properties.generalCategory == .nonspacingMark
                    || properties.generalCategory == .spacingMark
            }
            let leading: String =
                switch pattern.unicodeScalars.first {
                case let first? where !isWordScalar(first) && !first.properties.isWhitespace: "(?<!\(wordClass))(?<!\(NSRegularExpression.escapedPattern(for: String(first))))"
                default: "(?<!\(wordClass))"
                }
            let trailing: String =
                switch pattern.unicodeScalars.last {
                case let last? where !isWordScalar(last) && !last.properties.isWhitespace: "(?!\(wordClass))(?!\(NSRegularExpression.escapedPattern(for: String(last))))"
                default: "(?!\(wordClass))"
                }
            return "\(leading)(?:\(body))\(trailing)"
        }
    }

    private func scan(_ regex: NSRegularExpression, in input: SearchInput, at target: NSRange? = nil) -> (found: [NSTextCheckingResult], isComplete: Bool) {
        let ranges = target.map { [$0] } ?? input.ranges ?? [NSRange(0..<input.text.utf16.count)]
        let clock = ContinuousClock()
        let deadline = clock.now + input.limit
        return ranges.reduce((found: [], isComplete: true)) { scanned, range in
            let remaining = scanned.isComplete ? deadline - clock.now : .zero
            let (found, isComplete) = regex.matches(in: input.text, options: [.withTransparentBounds, .withoutAnchoringBounds], range: range, within: remaining)
            let admitted = found.filter { hit in hit.range.upperBound <= range.upperBound && (target == nil || target == hit.range) }
            return (scanned.found + admitted, scanned.isComplete && isComplete)
        }
    }

    fileprivate mutating func publish(_ search: Search?, advancing plan: ReplacementPlan? = nil) {
        let anchor = currentSearch.flatMap { search in selectedIndex.map { search.matches[$0].location } }
        let keepSelection = search?.input == currentSearch?.input && plan == nil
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
            let active = selectedIndex.map { search.matches[$0] }
            let replacements: [EditorSourceEdit.Replacement]
            switch (scope, active, search.expression) {
            case (.active, nil, _): return nil
            case (_, _, let regex?) where input.options.contains(.regularExpression):
                let (found, isComplete) = scan(regex, in: input, at: scope == .active ? active : nil)
                replacements = (isComplete ? found : []).map { hit in .init(range: hit.range, text: regex.replacementString(for: hit, in: input.text, offset: 0, template: replacement)) }
            default:
                let targets = scope == .all ? search.matches : active.map { [$0] } ?? []
                replacements = targets.map { .init(range: $0, text: replacement) }
            }
            let source = input.text as NSString
            let edit = EditorSourceEdit(replacements.filter { !source.substring(with: $0.range).utf8.elementsEqual($0.text.utf8) })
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
            case .session(let session): session.document.content.string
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
                        TextField(LocalizedStringResource("Replace", bundle: .module), text: $query.replacement).textFieldStyle(.framed)
                        Button(LocalizedStringResource("Replace", bundle: .module)) { replace(.active, matching: input, version: version) }.disabled(!canReplace)
                        Button(LocalizedStringResource("Replace All", bundle: .module)) { replace(.all, matching: input, version: version) }.disabled(!canReplaceAll)
                    }
                } label: {
                    findRow(result)
                }.disclosureGroupStyle(.automatic)
            case .readOnly: findRow(result)
            }
        }.padding(metrics.contentPadding ?? theme.spacing.sm).surface(.panel, in: theme.surfaceShape(.panel)).environment(\.fieldChrome, .inset).onExitCommand(perform: onDismiss).task(id: input) {
            let result = await query.search(input)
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
            let action = scope == .all ? String(localized: "Replace All", bundle: .module) : String(localized: "Replace", bundle: .module)
            switch session.replace(plan.edit, at: version, selectionStart: input.ranges == nil ? .after : .before, actionName: action) {
            case let content?:
                let updated = query.input(for: content.string, ranges: input.ranges.map { _ in session.selectedRanges })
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
        case (0, nil, _): LocalizedStringResource("No matches", bundle: .module).resolved(in: locale)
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
            case (0, nil, _): Text("No matches", bundle: .module)
            case (let count?, nil, let index?): Text("\(Text(index + 1, format: .number)) of \(Text(count, format: .number))", bundle: .module)
            case (let count?, nil, nil): Text(count, format: .number)
            }
        let announcement = summaryAnnouncement(for: result) ?? ""
        return HStack(spacing: metrics.controlSpacing ?? theme.spacing.xs) {
            SearchField(LocalizedStringResource("Find", bundle: .module), text: $query.pattern, clearsOnEscape: false).fieldValidation(validation).focused($isFindFocused).onAppear {
                query.adoptSharedPattern()
                isFindFocused = true
            }.onFieldKey([.return]) { press in
                step(by: press.modifiers.contains(.shift) ? -1 : 1)
                return true
            }
            summary.font(theme.typography.caption).monospacedDigit().foregroundStyle(theme.colors[validation.traits.role ?? .secondary]).frame(minWidth: metrics.summaryMinWidth, alignment: .trailing)
                .accessibilityLabel(Text("Match count", bundle: .module)).accessibilityValue(Text(verbatim: announcement))
            optionToggle(.caseSensitive, LocalizedStringResource("Match case", bundle: .module), systemImage: "textformat")
            optionToggle(.wholeWord, LocalizedStringResource("Whole word", bundle: .module), systemImage: "character.textbox")
            optionToggle(.regularExpression, LocalizedStringResource("Regular expression", bundle: .module), systemImage: "asterisk")
            optionToggle(.wrapAround, LocalizedStringResource("Wrap around", bundle: .module), systemImage: "repeat")
            switch document {
            case .session: optionToggle(.inSelection, LocalizedStringResource("Find in Selection", bundle: .module), systemImage: "selection.pin.in.out")
            case .readOnly, .editable: EmptyView()
            }
            Group {
                Button(LocalizedStringResource("Previous match", bundle: .module), systemImage: "chevron.up") { step(by: -1) }.keyboardShortcut("g", modifiers: [.command, .shift]).help(
                    Text("Previous match", bundle: .module))
                Button(LocalizedStringResource("Next match", bundle: .module), systemImage: "chevron.down") { step(by: 1) }.keyboardShortcut("g").help(Text("Next match", bundle: .module))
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

extension String { fileprivate func hasSameBytes(as other: String) -> Bool { isTriviallyIdentical(to: other) || utf8.elementsEqual(other.utf8) } }

extension EnvironmentValues { @Entry public var findReplacePanelMetrics = FindReplacePanelMetrics.standard }

extension View { public func findReplacePanelMetrics(_ metrics: FindReplacePanelMetrics) -> some View { environment(\.findReplacePanelMetrics, metrics) } }
