public import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct FindReplaceQuery: Equatable, Sendable {
    public enum Match: CaseIterable, Hashable, Sendable {
        case contains
        case prefix
        case wholeWord
        case regularExpression

        var label: Text {
            switch self {
                case .contains: Text("Contains", bundle: .module)
                case .prefix: Text("Starts with", bundle: .module)
                case .wholeWord: Text("Whole word", bundle: .module)
                case .regularExpression: Text("Regular expression", bundle: .module)
            }
        }
    }

    public var pattern: String
    public var replacement: String
    public var match: Match
    public var caseSensitive: Bool

    public init(pattern: String = "", replacement: String = "", match: Match = .contains, caseSensitive: Bool = false) {
        self.pattern = pattern
        self.replacement = replacement
        self.match = match
        self.caseSensitive = caseSensitive
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.match == rhs.match && lhs.caseSensitive == rhs.caseSensitive
            && lhs.pattern.utf8.elementsEqual(rhs.pattern.utf8)
            && lhs.replacement.utf8.elementsEqual(rhs.replacement.utf8)
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct InlineSearchField: View {
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var localFocus: Bool
    @State private var consumedEscape = false
    @Binding private var query: String
    private let title: LocalizedStringResource
    private let prompt: Text?
    private let externalFocus: FocusState<Bool>.Binding?
    private let cancel: (() -> Void)?

    public init(
        text: Binding<String>,
        title: LocalizedStringResource? = nil,
        prompt: Text? = nil,
        focus: FocusState<Bool>.Binding? = nil,
        onCancel: (() -> Void)? = nil,
    ) {
        self.title = title ?? .search
        _query = text
        self.prompt = prompt
        externalFocus = focus
        cancel = onCancel
    }

    private var focus: FocusState<Bool>.Binding { externalFocus ?? $localFocus }

    public var body: some View {
        HStack(spacing: 6) {
            FieldFrame(focused: focus.wrappedValue) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    TextField(title, text: $query, prompt: prompt)
                        .textFieldStyle(.plain)
                        .focused(focus)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .writingToolsBehavior(.disabled)
                        .accessibilityAddTraits(.isSearchField)
                        .onKeyPress(.escape, phases: .all, action: handleEscape)
                    if !query.isEmpty {
                        Button {
                            query = ""
                            focus.wrappedValue = true
                        } label: {
                            Label {
                                Text("Clear search", bundle: .module)
                            } icon: {
                                Image(systemName: "xmark.circle.fill")
                            }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    }
                }
            }
            if let cancel {
                Button {
                    cancelSearch(cancel)
                } label: {
                    Text("Cancel", bundle: .module)
                }
            }
        }
        .onChange(of: focus.wrappedValue) { _, focused in
            if !focused { consumedEscape = false }
        }
        .onDisappear { consumedEscape = false }
    }

    private func handleEscape(_ press: KeyPress) -> KeyPress.Result {
        if press.phase == .down {
            consumedEscape = isEnabled && press.modifiers.subtracting(.capsLock).isEmpty && (!query.isEmpty || cancel != nil)
            guard consumedEscape else { return .ignored }
            if query.isEmpty, let cancel {
                cancelSearch(cancel)
            } else {
                query = ""
            }
            return .handled
        }
        let consumed = consumedEscape
        if press.phase == .up { consumedEscape = false }
        return consumed ? .handled : .ignored
    }

    private func cancelSearch(_ action: () -> Void) {
        if !query.isEmpty { query = "" }
        focus.wrappedValue = false
        action()
    }
}

public struct FindReplacePanel<Scope: Hashable>: View {
    @Environment(\.isEnabled) private var isEnabled
    @Binding private var query: FindReplaceQuery
    @Binding private var scope: Scope
    private let scopes: OrderedSet<Scope>?
    private let label: (Scope) -> Text
    private let onFind: (FindReplaceQuery, Scope) -> Void
    private let onReplaceAll: ((FindReplaceQuery, Scope) -> Void)?

    public init(
        query: Binding<FindReplaceQuery>,
        scope: Binding<Scope>,
        scopes: [Scope]? = nil,
        label: @escaping (Scope) -> Text,
        onFind: @escaping (FindReplaceQuery, Scope) -> Void,
        onReplaceAll: ((FindReplaceQuery, Scope) -> Void)? = nil,
    ) {
        _query = query
        _scope = scope
        self.scopes = scopes.map { OrderedSet($0) }
        self.label = label
        self.onFind = onFind
        self.onReplaceAll = onReplaceAll
    }

    private var availableScope: Scope? {
        let selected = scope
        guard let scopes else { return selected }
        return scopes.firstIndex(of: selected).map { scopes[$0] }
    }

    public var body: some View {
        let scopeIsAvailable = availableScope != nil
        let canSubmit = !query.pattern.isEmpty && scopeIsAvailable
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                InlineSearchField(text: $query.pattern, title: .find)
                    .onSubmit { submit(onFind) }
                    .submitScope()
                submitButton(Text(.find), enabled: canSubmit, action: onFind)
            }
            HStack {
                if let scopes, scopes.count > 1 || !scopeIsAvailable {
                    Picker(selection: $scope) {
                        if !scopeIsAvailable {
                            Text("None", bundle: .module).tag(scope).selectionDisabled()
                        }
                        ForEach(scopes, id: \.self, content: label)
                    } label: {
                        Text("Scope", bundle: .module)
                    }
                    .disabled(scopes.isEmpty)
                }
                Picker(selection: $query.match) {
                    ForEach(FindReplaceQuery.Match.allCases, id: \.self) { match in
                        match.label
                    }
                } label: {
                    Text("Match", bundle: .module)
                }
                Toggle(isOn: $query.caseSensitive) { Text("Match case", bundle: .module) }
            }
            if let onReplaceAll {
                HStack {
                    TextField(text: $query.replacement) { Text("Replace with", bundle: .module) }
                        .autocorrectionDisabled()
                        .writingToolsBehavior(.disabled)
                        .submitScope()
                    submitButton(Text("Replace All", bundle: .module), enabled: canSubmit, action: onReplaceAll)
                }
            }
        }
    }

    private func submitButton(_ title: Text, enabled: Bool, action: @escaping (FindReplaceQuery, Scope) -> Void) -> some View {
        Button {
            submit(action)
        } label: {
            title
        }
        .disabled(!enabled)
    }

    private func submit(_ action: (FindReplaceQuery, Scope) -> Void) {
        guard isEnabled else { return }
        let request = query
        guard !request.pattern.isEmpty, let availableScope else { return }
        action(request, availableScope)
    }
}
