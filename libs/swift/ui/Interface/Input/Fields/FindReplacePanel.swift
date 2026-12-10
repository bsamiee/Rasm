internal import Appearance
public import Foundation
internal import Motion
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct FindOptions: OptionSet, Codable, Hashable, Sendable {
    public static let caseSensitive = Self(rawValue: 1 << 0)
    public static let wholeWord = Self(rawValue: 1 << 1)
    public static let regularExpression = Self(rawValue: 1 << 2)
    public static let wrapAround = Self(rawValue: 1 << 3)

    public static let standard: Self = [.wrapAround]

    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }
}

public enum FindDirection: Hashable, CaseIterable, Sendable {
    case next
    case previous
}

// --- [MODELS] --------------------------------------------------------------------------

public struct FindQuery: Equatable, Hashable, Sendable {
    public var pattern: String
    public var replacement: String
    public var options: FindOptions

    public init(
        pattern: String = "",
        replacement: String = "",
        options: FindOptions = .standard,
    ) {
        self.pattern = pattern
        self.replacement = replacement
        self.options = options
    }
}

public struct FindMatch: Equatable, Hashable, Sendable {
    public let range: NSRange

    public init(range: NSRange) {
        self.range = range
    }
}

public struct FindReplaceResult: Equatable, Sendable {
    public let matches: [FindMatch]
    public let patternError: String?

    public init(matches: [FindMatch] = [], patternError: String? = nil) {
        self.matches = matches
        self.patternError = patternError
    }

    public static let empty = Self()
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum FindReplaceEngine: Sendable {
    public static func search(_ query: FindQuery, in text: String) -> FindReplaceResult {
        guard !query.pattern.isEmpty else { return .empty }
        let pattern: String =
            switch (query.options.contains(.regularExpression), query.options.contains(.wholeWord)) {
                case (true, true): "\\b(?:\(query.pattern))\\b"
                case (true, false): query.pattern
                case (false, true): "\\b\(NSRegularExpression.escapedPattern(for: query.pattern))\\b"
                case (false, false): NSRegularExpression.escapedPattern(for: query.pattern)
            }
        let regexOptions: NSRegularExpression.Options = query.options.contains(.caseSensitive) ? [] : [.caseInsensitive]
        do {
            let regex = try NSRegularExpression(pattern: pattern, options: regexOptions)
            let fullRange = NSRange(location: 0, length: text.utf16.count)
            let hits = regex.matches(in: text, options: [], range: fullRange)
                .filter { match in match.range.length > 0 }
                .map { match in FindMatch(range: match.range) }
            return FindReplaceResult(matches: hits)
        } catch {
            return FindReplaceResult(matches: [], patternError: error.localizedDescription)
        }
    }

    public static func stepIndex(
        current: Int?,
        count: Int,
        direction: FindDirection,
        wrapAround: Bool,
    ) -> Int? {
        guard count > 0 else { return nil }
        guard let current, (0..<count).contains(current) else {
            return direction == .next ? 0 : count - 1
        }
        let candidate = direction == .next ? current + 1 : current - 1
        return switch (candidate, wrapAround) {
            case (0..<count, _): candidate
            case (_, true): candidate < 0 ? count - 1 : 0
            case (_, false): min(max(candidate, 0), count - 1)
        }
    }

    public static func replacing(
        match: FindMatch,
        in text: String,
        with query: FindQuery,
    ) -> (text: String, insertedRange: NSRange)? {
        let source = text as NSString
        guard match.range.location >= 0,
            match.range.location + match.range.length <= source.length
        else { return nil }
        let replacementText: String? =
            if query.options.contains(.regularExpression) {
                switch Result(catching: {
                    try NSRegularExpression(
                        pattern: query.pattern,
                        options: query.options.contains(.caseSensitive) ? [] : [.caseInsensitive],
                    )
                }) {
                    case .success(let regex):
                        regex.firstMatch(in: text, options: [], range: match.range).map { hit in
                            regex.replacementString(for: hit, in: text, offset: 0, template: query.replacement)
                        }
                    case .failure:
                        nil
                }
            } else {
                query.replacement
            }
        guard let replacementText else { return nil }
        let updated = source.replacingCharacters(in: match.range, with: replacementText)
        return (updated, NSRange(location: match.range.location, length: replacementText.utf16.count))
    }

    public static func replacingAll(
        in text: String,
        with query: FindQuery,
    ) -> (text: String, count: Int)? {
        let outcome = search(query, in: text)
        guard outcome.patternError == nil, !outcome.matches.isEmpty else { return nil }
        let updated = outcome.matches.reversed().reduce(text) { current, match in
            replacing(match: match, in: current, with: query)?.text ?? current
        }
        return (updated, outcome.matches.count)
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FindReplacePanel: View {
    @Binding private var query: FindQuery
    private let matchCount: Int
    private let activeMatchIndex: Int?
    private let patternError: String?
    private let showsReplace: Bool
    private let onStep: @MainActor (FindDirection) -> Void
    private let onReplace: (@MainActor () -> Void)?
    private let onReplaceAll: (@MainActor () -> Void)?
    private let onDismiss: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.motionPolicy) private var motionPolicy
    @State private var isReplaceExpanded: Bool

    public init(
        query: Binding<FindQuery>,
        matchCount: Int,
        activeMatchIndex: Int? = nil,
        patternError: String? = nil,
        showsReplace: Bool = true,
        onStep: @escaping @MainActor (FindDirection) -> Void,
        onReplace: (@MainActor () -> Void)? = nil,
        onReplaceAll: (@MainActor () -> Void)? = nil,
        onDismiss: @escaping @MainActor () -> Void,
    ) {
        _query = query
        self.matchCount = max(0, matchCount)
        self.activeMatchIndex = activeMatchIndex
        self.patternError = patternError
        self.showsReplace = showsReplace
        self.onStep = onStep
        self.onReplace = onReplace
        self.onReplaceAll = onReplaceAll
        self.onDismiss = onDismiss
        _isReplaceExpanded = State(initialValue: showsReplace && onReplace != nil)
    }

    private var validation: FieldValidation {
        patternError.map { message in .invalid(Text(verbatim: message)) } ?? .valid
    }

    private var summaryText: Text {
        switch (query.pattern.isEmpty, patternError != nil, matchCount, activeMatchIndex) {
            case (true, _, _, _):
                Text(verbatim: "")
            case (false, true, _, _):
                Text(.error)
            case (false, false, 0, _):
                Text("No matches", bundle: .module)
            case (false, false, let total, let index?) where (0..<total).contains(index):
                Text("\(Text(index + 1, format: .number)) of \(Text(total, format: .number))", bundle: .module)
            case (false, false, let total, _):
                Text(total, format: .number)
        }
    }

    public var body: some View {
        let shape = theme.radii.concentricShape(tier: .panel)
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            HStack(spacing: theme.spacing.xs) {
                if showsReplace, onReplace != nil {
                    Button {
                        isReplaceExpanded.toggle()
                    } label: {
                        Image(systemName: isReplaceExpanded ? "chevron.down" : "chevron.right")
                            .font(theme.typography.caption)
                            .foregroundStyle(theme.colors.secondary)
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(isReplaceExpanded ? "Hide replace" : "Show replace", bundle: .module))
                }

                FieldControl(
                    LocalizedStringResource("Find", bundle: #bundle),
                    text: $query.pattern,
                    mode: .search(prompt: Text(.find), showsClearButton: true) {
                        onStep(.next)
                    },
                    validation: validation,
                    chrome: .inset,
                )

                summaryText
                    .font(theme.typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(patternError != nil ? theme.colors.destructive : theme.colors.secondary)
                    .frame(minWidth: 52, alignment: .trailing)

                optionToggle(flag: .caseSensitive, symbol: "textformat", label: LocalizedStringResource("Match case", bundle: #bundle))
                optionToggle(flag: .wholeWord, symbol: "character.textbox", label: LocalizedStringResource("Whole word", bundle: #bundle))
                optionToggle(flag: .regularExpression, symbol: "asterisk", label: LocalizedStringResource("Regular expression", bundle: #bundle))

                Button {
                    onStep(.previous)
                } label: {
                    Image(systemName: "chevron.up")
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(matchCount == 0)
                .accessibilityLabel(Text("Previous match", bundle: .module))

                Button {
                    onStep(.next)
                } label: {
                    Image(systemName: "chevron.down")
                }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(matchCount == 0)
                .accessibilityLabel(Text("Next match", bundle: .module))

                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(.dismiss))
            }

            if showsReplace, isReplaceExpanded, let onReplace {
                HStack(spacing: theme.spacing.xs) {
                    FieldControl(
                        LocalizedStringResource("Replace", bundle: #bundle),
                        text: $query.replacement,
                        mode: .plain(prompt: Text("Replace", bundle: .module)),
                        chrome: .inset,
                    )

                    Button(LocalizedStringResource("Replace", bundle: #bundle)) {
                        onReplace()
                    }
                    .disabled(matchCount == 0 || activeMatchIndex == nil)

                    if let onReplaceAll {
                        Button(LocalizedStringResource("Replace All", bundle: #bundle)) {
                            onReplaceAll()
                        }
                        .disabled(matchCount == 0)
                    }
                }
                .padding(.leading, 24)
            }
        }
        .padding(theme.spacing.sm)
        .surface(.panel, in: shape)
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
        .motionAnimation(theme.motion.animation(for: .snappy, policy: motionPolicy), value: isReplaceExpanded)
    }

    private func optionToggle(flag: FindOptions, symbol: String, label: LocalizedStringResource) -> some View {
        let isActive = query.options.contains(flag)
        return Button {
            query.options.formSymmetricDifference(flag)
        } label: {
            Image(systemName: symbol)
                .font(theme.typography.caption)
                .foregroundStyle(isActive ? theme.colors.accent : theme.colors.secondary)
                .frame(width: 22, height: 22)
                .background {
                    if isActive {
                        theme.radii.concentricShape(tier: .control)
                            .fill(theme.colors[.selected])
                    }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}
