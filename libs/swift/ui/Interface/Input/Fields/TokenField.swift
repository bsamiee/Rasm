internal import Algorithms
internal import AppKit
private import CasePathsCore
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct TokenField<Token: Hashable>: View {
    fileprivate let title: LocalizedStringResource

    @Binding fileprivate var tokens: [Token]

    fileprivate let prompt: LocalizedStringResource?
    fileprivate let separators: CharacterSet
    fileprivate let list: TokenList<Token>
    fileprivate let suggestions: (String) -> [Token]

    @State fileprivate var refusal: TokenList<Token>.Refusal?

    public init(
        _ title: LocalizedStringResource, tokens: Binding<[Token]>, prompt: LocalizedStringResource? = nil, limit: Int? = nil, separators: CharacterSet? = nil, label: @escaping (Token) -> String,
        parse: @escaping (String) -> Token?, suggestions: @escaping (String) -> [Token] = { _ in [] }
    ) {
        (self.title, _tokens, self.prompt, self.suggestions) = (title, tokens, prompt, suggestions)
        self.separators = separators ?? NSTokenField.defaultTokenizingCharacterSet.union(.newlines)
        list = TokenList(limit: max(0, limit ?? .max), label: label, parse: parse)
    }

    public var body: some View { TokenFieldHost(input: self, tokens: tokens).fieldFrame().fieldValidation(refusal.map { .warning($0.message) } ?? .valid) }
}

extension TokenField where Token == String {
    public init(
        _ title: LocalizedStringResource, tokens: Binding<[String]>, prompt: LocalizedStringResource? = nil, limit: Int? = nil, separators: CharacterSet? = nil,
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

    let limit: Int
    let label: (Token) -> String
    let parse: (String) -> Token?

    func entry(for text: String) -> Any { parse(text.trimmingCharacters(in: .whitespacesAndNewlines)).map { token -> Any in Entry(token: token) } ?? text }

    func title(of entry: Any) -> String? { (entry as? Entry).map { entry in label(entry.token) } ?? entry as? String }

    func admitting(_ candidates: [Any], after tokens: [Token] = []) -> (entries: [Entry], refusal: Refusal?) {
        let start: (entries: [Entry], refusal: Refusal?, known: Set<Token>) = ([], nil, Set(tokens))
        let read = candidates.reduce(into: start) { state, candidate in
            switch candidate as? Entry {
            case nil: state.refusal = .unreadable(title(of: candidate) ?? "")
            case let entry? where state.known.contains(entry.token): state.refusal = .repeated(label(entry.token))
            case .some where state.known.count >= limit: state.refusal = .full(limit)
            case let entry?:
                state.entries.append(entry)
                state.known.insert(entry.token)
            }
        }
        return (read.entries, read.refusal)
    }

    func finished(_ entries: [Any], in text: String) -> [Any] {
        let marks = text.utf16.lazy.map { Int($0) == NSTextAttachment.character }.chunked { left, right in !left && !right }
        return zip(entries, marks).compactMap { entry, mark in mark.first == true ? entry : nil }
    }
}

private struct TokenFieldHost<Token: Hashable>: NSViewRepresentable {
    @MainActor final class Coordinator: NSObject, NSTokenFieldDelegate {
        var host: TokenField<Token>
        private var shown: [Token]?
        private var replaced: Token?

        init(_ host: TokenField<Token>) { self.host = host }

        private var kept: [Token] { (shown ?? []).filter { token in token != replaced } }

        func show(_ tokens: [Token], in field: NSTokenField) {
            switch shown {
            case tokens?: return
            case _ where (field.currentEditor() as? NSTextView)?.hasMarkedText() == true: return
            case .some, nil:
                (shown, replaced) = (tokens, nil)
                field.objectValue = tokens.map(TokenList<Token>.Entry.init(token:))
            }
        }

        func controlTextDidChange(_ notification: Notification) { receive(notification) }

        func controlTextDidEndEditing(_ notification: Notification) { receive(notification) }

        private func receive(_ notification: Notification) {
            let field = notification.object as? NSTokenField
            switch (field, field?.currentEditor() as? NSTextView) {
            case (let field?, _) where notification.name == NSControl.textDidEndEditingNotification: store(field.objectValue as? [Any] ?? [], from: field)
            case (let field?, let editor?) where !editor.hasMarkedText():
                let text = editor.string
                host.$refusal.commit(text.utf16.allSatisfy { Int($0) == NSTextAttachment.character } ? host.refusal : nil)
                store(host.list.finished(field.objectValue as? [Any] ?? [], in: text), from: field)
            case (_, _): return
            }
        }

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
            let candidates = shown.count < host.list.limit ? host.suggestions(text) : []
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
            let tokens = shown == host.tokens ? host.list.admitting(entries).entries.map(\.token) : nil
            replaced = nil
            host.$tokens.commit(tokens ?? host.tokens)
            shown = tokens?.count == entries.count ? tokens : nil
            show(host.tokens, in: field)
            field.invalidateIntrinsicContentSize()
        }
    }

    let input: TokenField<Token>
    let tokens: [Token]

    func makeCoordinator() -> Coordinator { Coordinator(input) }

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
        context.coordinator.host = input
        field.isEnabled = environment.isEnabled
        field.font = (environment.font ?? environment.theme.typography.body).resolve(in: environment.fontResolutionContext).ctFont as NSFont
        field.placeholderString = input.prompt?.resolved(in: environment.locale)
        field.tokenizingCharacterSet = input.separators
        field.setAccessibilityLabel(input.title.resolved(in: environment.locale))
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
