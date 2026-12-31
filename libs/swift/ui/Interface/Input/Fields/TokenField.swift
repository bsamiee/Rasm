internal import Algorithms
internal import AppKit
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct TokenField<Token: Hashable>: View {
    private let title: LocalizedStringResource

    @Binding private var tokens: [Token]

    private let prompt: LocalizedStringResource?
    private let separators: CharacterSet
    private let list: TokenList<Token>
    private let suggestions: (String) -> [Token]

    @State private var refusal: TokenList<Token>.Refusal?

    public init(
        _ title: LocalizedStringResource, tokens: Binding<[Token]>, prompt: LocalizedStringResource? = nil, limit: Int? = nil, separators: CharacterSet = CharacterSet(charactersIn: ",\n"),
        label: @escaping (Token) -> String, parse: @escaping (String) -> Token?, suggestions: @escaping (String) -> [Token] = { _ in [] }
    ) {
        (self.title, _tokens, self.prompt, self.separators, self.suggestions) = (title, tokens, prompt, separators, suggestions)
        list = TokenList(limit: limit, label: label, parse: parse)
    }

    public var body: some View {
        TokenFieldHost(title: title, tokens: $tokens, prompt: prompt, separators: separators, list: list, suggestions: suggestions, refusal: $refusal).fieldFrame().fieldValidation(
            refusal.map { .warning($0.message) } ?? .valid)
    }
}

extension TokenField where Token == String {
    public init(
        _ title: LocalizedStringResource, tokens: Binding<[String]>, prompt: LocalizedStringResource? = nil, limit: Int? = nil, separators: CharacterSet = CharacterSet(charactersIn: ",\n"),
        suggestions: @escaping (String) -> [String] = { _ in [] }
    ) { self.init(title, tokens: tokens, prompt: prompt, limit: limit, separators: separators, label: \.self, parse: { text in text.isEmpty ? nil : text }, suggestions: suggestions) }
}

struct TokenList<Token: Hashable> {
    struct Entry { let token: Token }

    enum Refusal: Hashable, Sendable {
        case unreadable(String)
        case repeated(String)
        case full(Int)

        var message: Text {
            switch self {
            case .unreadable(let text): Text("“\(text)” is not accepted.", bundle: .module)
            case .repeated(let title): Text("“\(title)” is already there.", bundle: .module)
            case .full(let limit): Text("No more than \(limit, format: .number) entries fit.", bundle: .module)
            }
        }
    }

    static var mark: Unicode.Scalar { "\u{FFFC}" }

    let limit: Int?
    let label: (Token) -> String
    let parse: (String) -> Token?

    func entry(for text: String) -> Any {
        switch parse(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case let token?: Entry(token: token)
        case nil: text
        }
    }

    func title(of entry: Any) -> String? { (entry as? Entry).map { entry in label(entry.token) } ?? entry as? String }

    func admitting(_ candidates: [Any], after tokens: [Token] = []) -> (entries: [Entry], refusal: Refusal?) {
        let start: (entries: [Entry], refusal: Refusal?, known: Set<Token>) = ([], nil, Set(tokens))
        let read = candidates.reduce(into: start) { state, candidate in
            switch candidate as? Entry {
            case nil: state.refusal = .unreadable(title(of: candidate) ?? "")
            case let entry? where state.known.contains(entry.token): state.refusal = .repeated(label(entry.token))
            case .some where state.known.count >= limit ?? .max: state.refusal = .full(state.known.count)
            case let entry?:
                state.entries.append(entry)
                state.known.insert(entry.token)
            }
        }
        return (read.entries, read.refusal)
    }

    func finished(_ entries: [Any], in text: String) -> [Any] {
        let marks = text.unicodeScalars.map { scalar in scalar == Self.mark }.chunked { left, right in !left && !right }
        return zip(entries, marks).compactMap { entry, mark in mark.first == true ? entry : nil }
    }
}

private struct TokenFieldHost<Token: Hashable>: NSViewRepresentable {
    @MainActor final class Coordinator: NSObject, NSTokenFieldDelegate {
        var host: TokenFieldHost
        private var shown: [Token]?
        private var replaced: Token?

        init(_ host: TokenFieldHost) { self.host = host }

        private var kept: [Token] { (shown ?? []).filter { token in token != replaced } }

        func show(_ tokens: [Token], in field: NSTokenField) {
            let entries = tokens == shown ? nil : tokens.map { token in TokenList<Token>.Entry(token: token) }
            entries.map { entries in
                (shown, replaced) = (tokens, nil)
                field.objectValue = entries
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            (notification.object as? NSTokenField).map { field in
                let text = field.currentEditor()?.string ?? ""
                host.$refusal.commit(text.unicodeScalars.allSatisfy { scalar in scalar == TokenList<Token>.mark } ? host.refusal : nil)
                store(host.list.finished(field.objectValue as? [Any] ?? [], in: text), from: field)
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) { (notification.object as? NSTokenField).map { field in store(field.objectValue as? [Any] ?? [], from: field) } }

        func control(_: NSControl, textView _: NSTextView, doCommandBy command: Selector) -> Bool {
            replaced = command == #selector(NSResponder.cancelOperation) ? nil : replaced
            return false
        }

        func tokenField(_: NSTokenField, representedObjectForEditing text: String) -> Any? { host.list.entry(for: text) }

        func tokenField(_: NSTokenField, displayStringForRepresentedObject entry: Any) -> String? { host.list.title(of: entry) }

        func tokenField(_: NSTokenField, editingStringForRepresentedObject entry: Any) -> String? {
            replaced = (entry as? TokenList<Token>.Entry)?.token
            return host.list.title(of: entry)
        }

        func tokenField(_: NSTokenField, shouldAdd entries: [Any], at _: Int) -> [Any] {
            let (admitted, refusal) = host.list.admitting(entries, after: kept)
            host.$refusal.commit(refusal)
            return admitted
        }

        func tokenField(_: NSTokenField, completionsForSubstring text: String, indexOfToken _: Int, indexOfSelectedItem selected: UnsafeMutablePointer<Int>?) -> [Any]? {
            unsafe selected?.pointee = -1
            let shown = Set(kept)
            let candidates = shown.count < host.list.limit ?? .max ? host.suggestions(text) : []
            return candidates.lazy.filter { !shown.contains($0) }.uniqued().map(host.list.label)
        }

        func tokenField(_: NSTokenField, writeRepresentedObjects entries: [Any], to pasteboard: NSPasteboard) -> Bool {
            pasteboard.setString(entries.compactMap(host.list.title).joined(separator: "\n"), forType: .string)
        }

        func tokenField(_: NSTokenField, readFrom pasteboard: NSPasteboard) -> [Any]? {
            pasteboard.string(forType: .string).map { text in text.components(separatedBy: host.separators.union(.newlines)).filter { part in part.contains { !$0.isWhitespace } }.map(host.list.entry)
            }
        }

        private func store(_ entries: [Any], from field: NSTokenField) {
            let tokens = host.list.admitting(entries).entries.map(\.token)
            replaced = nil
            host.$tokens.commit(tokens)
            shown = tokens.count == entries.count ? tokens : nil
            show(host.tokens, in: field)
            field.invalidateIntrinsicContentSize()
        }
    }

    let title: LocalizedStringResource

    @Binding var tokens: [Token]

    let prompt: LocalizedStringResource?
    let separators: CharacterSet
    let list: TokenList<Token>
    let suggestions: (String) -> [Token]

    @Binding var refusal: TokenList<Token>.Refusal?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTokenField {
        let field = NSTokenField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.lineBreakMode = .byWordWrapping
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTokenField, context: Context) {
        let environment = context.environment
        context.coordinator.host = self
        field.isEnabled = environment.isEnabled
        field.font = (environment.font ?? environment.theme.typography.body).resolve(in: environment.fontResolutionContext).ctFont as NSFont
        field.placeholderString = prompt?.resolved(in: environment.locale)
        field.tokenizingCharacterSet = separators
        field.setAccessibilityLabel(title.resolved(in: environment.locale))
        context.coordinator.show(tokens, in: field)
    }

    static func dismantleNSView(_ field: NSTokenField, coordinator _: Coordinator) { field.delegate = nil }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: NSTokenField, context _: Context) -> CGSize? {
        proposal.width.map { width in
            let bounds = CGRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)
            let typed = (field.currentEditor() as? NSTextView)?.attributedString().boundingRect(with: bounds.size, options: .usesLineFragmentOrigin, context: nil).height
            return CGSize(width: width, height: max(typed ?? 0, field.cell?.cellSize(forBounds: bounds).height ?? 0).rounded(.up))
        }
    }
}
