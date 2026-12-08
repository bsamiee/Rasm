import AppKit
public import Foundation
public import SwiftUI

// --- [TYPES] -----------------------------------------------------------------------------

@MainActor
protocol BoundEditorDocument: AnyObject {
    var isAvailable: Bool { get }
    func synchronize(in editor: BoundTextView, publish: Bool) -> Bool?
    func isCurrent(in editor: NSTextView) -> Bool
}

// --- [MODELS] ----------------------------------------------------------------------------

@MainActor
enum EditorSource<Value> {
    nonisolated enum Identity: Hashable {
        case document(AnyHashable)
        case readOnly
    }

    case document(EditableField<Value>)
    case readOnly(Value)

    var id: Identity {
        switch self {
            case .document(let field): .document(field.id)
            case .readOnly: .readOnly
        }
    }

    var field: EditableField<Value>? {
        guard case .document(let field) = self else { return nil }
        return field
    }

    var value: Value? {
        switch self {
            case .document(let field): field.value
            case .readOnly(let text): text
        }
    }
}

struct EditorSelection {
    let ranges: [NSValue]
    let affinity: NSSelectionAffinity
}

// --- [SERVICES] --------------------------------------------------------------------------

@MainActor
final class EditorDocument<Value>: BoundEditorDocument {
    var content: EditorSource<Value>?
    var isAvailable: Bool { content?.value != nil }
    private var accepted: Value?
    private let empty: Value
    private let read: (NSTextView) -> Value
    private let replace: (NSTextView, Value) -> Void
    private let source: (Value) -> String
    private let equals: (Value, Value) -> Bool
    private let snapshot: (Value) -> Value

    init(
        empty: Value,
        read: @escaping (NSTextView) -> Value,
        replace: @escaping (NSTextView, Value) -> Void,
        source: @escaping (Value) -> String,
        equals: @escaping (Value, Value) -> Bool,
        snapshot: @escaping (Value) -> Value = \.self,
    ) {
        self.empty = empty
        self.read = read
        self.replace = replace
        self.source = source
        self.equals = equals
        self.snapshot = snapshot
    }

    func synchronize(in editor: BoundTextView, publish: Bool) -> Bool? {
        guard let incoming = content?.value else {
            withdraw(from: editor)
            return nil
        }
        guard let accepted, equals(accepted, incoming) else {
            self.accepted = snapshot(incoming)
            editor.documentUndo.removeAllActions(withTarget: self)
            return apply(incoming, in: editor)
        }
        if publish, editor.isEditable {
            let native = read(editor)
            guard !equals(native, incoming) else { return false }
            let previousSelection = editor.selectionBeforeEditing ?? editor.editorSelection
            return commit(snapshot(native), replacing: accepted, selection: previousSelection, in: editor)
        }
        return apply(incoming, in: editor)
    }

    func isCurrent(in editor: NSTextView) -> Bool {
        guard let accepted, let value = content?.value else { return false }
        let current = source(accepted) as NSString
        return current.isEqual(to: source(value)) && current.isEqual(to: editor.string)
    }

    private func apply(_ value: Value, in editor: BoundTextView) -> Bool {
        guard !equals(read(editor), value) else { return false }
        replace(editor, value)
        return true
    }

    private func withdraw(from editor: BoundTextView) {
        guard accepted != nil else { return }
        accepted = nil
        editor.documentUndo.removeAllActions(withTarget: self)
        _ = apply(empty, in: editor)
    }

    private func commit(
        _ proposal: Value,
        replacing previous: Value,
        selection: EditorSelection,
        in editor: BoundTextView,
    ) -> Bool? {
        guard let field = content?.field else { return nil }
        let id = EditorSource<Value>.Identity.document(field.id)
        let applied = field.commit(proposal, replacing: previous)
        let currentValue = applied ?? field.value
        guard content?.id == id else { return nil }
        guard let value = currentValue else {
            withdraw(from: editor)
            return nil
        }
        if !equals(previous, value) {
            let current = equals(proposal, value) ? proposal : snapshot(value)
            accepted = current
            if applied == nil {
                editor.documentUndo.removeAllActions(withTarget: self)
            } else {
                editor.documentUndo.registerUndo(withTarget: self) { [weak editor] document in
                    guard let editor else { return }
                    editor.restoreEdit(selection: selection) {
                        guard document.content?.id == id else { return false }
                        return document.commit(previous, replacing: current, selection: editor.editorSelection, in: editor) == true
                    }
                }
            }
        }
        return apply(value, in: editor)
    }
}

class BoundTextView: NSTextView, NSTextViewDelegate {
    // --- [DOCUMENT]

    fileprivate let documentUndo = UndoManager()
    private var document: (any BoundEditorDocument)?
    private var selection: Binding<NSRange>?
    private var observedSelection: NSRange?
    private var refusedSelectionCorrection: NSRange?
    private var selectionUpdate: Task<Void, Never>?
    private var synchronizing = false
    private(set) var selectionBeforeEditing: EditorSelection?
    var hasCurrentDocument: Bool { document?.isAvailable == true }
    var hasCommittedText: Bool { !hasMarkedText() && document?.isCurrent(in: self) == true }
    var editorSelection: EditorSelection { EditorSelection(ranges: selectedRanges, affinity: selectionAffinity) }
    override var undoManager: UndoManager? { isEditable ? documentUndo : super.undoManager }

    func updateEditor(
        _ document: any BoundEditorDocument,
        selection: Binding<NSRange>?,
        editable: Bool,
        updatePresentation: () -> Void,
    ) {
        self.document = document
        self.selection = selection
        if selection == nil {
            observedSelection = nil
            refusedSelectionCorrection = nil
        }
        withoutPublishing {
            if isEditable != editable { isEditable = editable }
            synchronize(document, publish: false)
            updatePresentation()
        }
    }

    func disconnect() {
        selectionUpdate?.cancel()
        selectionUpdate = nil
        document = nil
        selection = nil
        observedSelection = nil
        refusedSelectionCorrection = nil
        selectionBeforeEditing = nil
        withoutPublishing {
            discardComposition()
            documentUndo.removeAllActions()
        }
        delegate = nil
    }

    func restoreEdit(selection: EditorSelection, _ restore: () -> Bool) {
        guard isEditable, hasCommittedText else { return }
        withoutPublishing {
            if restore() { restoreSelection(selection) }
        }
        finishEditing()
    }

    // --- [INPUT]

    override func insertText(_ value: Any, replacementRange: NSRange) {
        finishInput { super.insertText(value, replacementRange: replacementRange) }
    }

    override func setMarkedText(_ value: Any, selectedRange: NSRange, replacementRange: NSRange) {
        finishInput { super.setMarkedText(value, selectedRange: selectedRange, replacementRange: replacementRange) }
    }

    override func unmarkText() {
        guard hasMarkedText() else {
            super.unmarkText()
            return
        }
        finishInput { super.unmarkText() }
    }

    private func discardComposition() {
        guard hasMarkedText() else { return }
        super.unmarkText()
        inputContext?.discardMarkedText()
        selectionBeforeEditing = nil
    }

    func textDidChange(_: Notification) { finishEditing() }

    func textView(_: NSTextView, shouldChangeTextInRanges _: [NSValue], replacementStrings _: [String]?) -> Bool {
        guard hasCurrentDocument else { return false }
        if !synchronizing, selectionBeforeEditing == nil { selectionBeforeEditing = editorSelection }
        return true
    }

    func textViewDidChangeSelection(_: Notification) {
        guard !synchronizing else { return }
        editorSelectionDidChange()
        guard let requested = observedSelection else { return }
        publishSelection(selectedRange(), replacing: requested)
    }

    func editorDidChange() {}
    func editorSelectionDidChange() {}

    private func finishInput(_ input: () -> Void) {
        if selectionBeforeEditing == nil { selectionBeforeEditing = editorSelection }
        withoutPublishing(input)
        finishEditing()
    }

    private func finishEditing() {
        guard !synchronizing, let document else { return }
        withoutPublishing {
            synchronize(document, publish: true)
            if !hasMarkedText() { selectionBeforeEditing = nil }
            editorDidChange()
        }
    }

    private func withoutPublishing(_ operation: () -> Void) {
        let wasSynchronizing = synchronizing
        synchronizing = true
        defer { synchronizing = wasSynchronizing }
        operation()
    }

    // --- [SELECTION]

    private func synchronize(_ document: any BoundEditorDocument, publish: Bool) {
        selectionUpdate?.cancel()
        selectionUpdate = nil
        if hasMarkedText() {
            guard !document.isAvailable else { return }
            discardComposition()
        }

        let previous = editorSelection
        guard let replaced = document.synchronize(in: self, publish: publish) else {
            observedSelection = nil
            refusedSelectionCorrection = nil
            return
        }
        let requested = selection?.wrappedValue
        let pending = requested == observedSelection ? nil : requested
        if pending != nil { refusedSelectionCorrection = nil }
        observedSelection = requested

        if let pending, string.containsEditorRange(pending) {
            if pending != selectedRange() {
                setSelectedRange(pending, affinity: previous.affinity, stillSelecting: false)
                scrollRangeToVisible(selectedRange())
            }
        } else if replaced {
            restoreSelection(previous)
        }

        guard let requested else { return }
        let actual = selectedRange()
        guard actual != requested else { return }
        if publish {
            publishSelection(actual, replacing: requested)
        } else if refusedSelectionCorrection != requested || string.containsEditorRange(requested) {
            selectionUpdate = Task { @MainActor [weak self] in
                guard !Task.isCancelled else { return }
                self?.publishSelection(actual, replacing: requested)
            }
        }
    }

    private func restoreSelection(_ previous: EditorSelection) {
        let source = string
        let current = selectedRanges
        let retained = previous.ranges.filter { value in source.containsEditorRange(value.rangeValue) }
        let available = retained.isEmpty ? current.filter { value in source.containsEditorRange(value.rangeValue) } : retained
        let ranges = available.isEmpty ? [NSValue(range: NSRange(location: source.utf16.count, length: 0))] : available
        if ranges != current || selectionAffinity != previous.affinity {
            setSelectedRanges(ranges, affinity: previous.affinity, stillSelecting: false)
        }
    }

    private func publishSelection(_ range: NSRange, replacing requested: NSRange) {
        guard range != requested, !hasMarkedText(), let document, let selection,
            document.isCurrent(in: self), selection.wrappedValue == requested,
            !hasMarkedText(), observedSelection == requested, selectedRange() == range, string.containsEditorRange(range)
        else { return }
        observedSelection = range
        selection.wrappedValue = range
        let accepted = selection.wrappedValue
        guard accepted != range, observedSelection == range,
            document.isCurrent(in: self), !hasMarkedText(), selectedRange() == range
        else { return }
        observedSelection = accepted
        if string.containsEditorRange(accepted) {
            refusedSelectionCorrection = nil
            withoutPublishing { setSelectedRange(accepted, affinity: selectionAffinity, stillSelecting: false) }
            scrollRangeToVisible(selectedRange())
            editorSelectionDidChange()
        } else {
            refusedSelectionCorrection = accepted
        }
    }
}

@MainActor
private final class RichTextActions {
    private struct DocumentReveal: Equatable {
        let destination: EditorSource<NSAttributedString>.Identity
        let request: RichTextEditor.RevealRequest
    }

    weak var editor: RichTextView?
    private var observedReveal: DocumentReveal?
    private var pendingReveal: DocumentReveal?

    func updateReveal(_ request: RichTextEditor.RevealRequest?, for destination: EditorSource<NSAttributedString>.Identity) {
        let reveal = request.map { request in DocumentReveal(destination: destination, request: request) }
        guard reveal != observedReveal else { return }
        observedReveal = reveal
        pendingReveal = reveal
    }

    func reveal(in editor: RichTextView, for destination: EditorSource<NSAttributedString>.Identity) {
        guard let pendingReveal, pendingReveal.destination == destination,
            editor.hasCommittedText, unsafe editor.window != nil,
            let scroll = editor.enclosingScrollView, !scroll.contentView.bounds.isEmpty,
            editor.string.containsEditorRange(pendingReveal.request.range)
        else { return }
        self.pendingReveal = nil
        editor.scrollRangeToVisible(pendingReveal.request.range)
    }
}

private final class RichTextScrollView: NSScrollView {
    override func layout() {
        super.layout()
        (documentView as? RichTextView)?.revealRequestedRange()
    }
}

private final class RichTextView: BoundTextView {
    // --- [DOCUMENT]

    private let document = EditorDocument<NSAttributedString>(
        empty: NSAttributedString(string: ""),
        read: { editor in editor.textContentStorage?.textStorage ?? editor.attributedString() },
        replace: { editor, value in
            if let content = editor.textContentStorage, let storage = content.textStorage {
                content.performEditingTransaction { storage.setAttributedString(value) }
            } else {
                (unsafe editor.textStorage)?.setAttributedString(value)
            }
        },
        source: \.string,
        equals: { first, second in (first.string as NSString).isEqual(to: second.string) && first.isEqual(to: second) },
        snapshot: NSAttributedString.init(attributedString:),
    )
    private weak var actions: RichTextActions?
    private var identity: EditorSource<NSAttributedString>.Identity?

    func update(
        _ content: EditorSource<NSAttributedString>,
        selection: Binding<NSRange>?,
        reveal: RichTextEditor.RevealRequest?,
        actions: RichTextActions,
        editable: Bool,
    ) {
        document.content = content
        self.actions = actions
        identity = content.id
        actions.updateReveal(reveal, for: content.id)
        updateEditor(document, selection: selection, editable: editable) { revealRequestedRange() }
    }

    override func disconnect() {
        super.disconnect()
        document.content = nil
        actions = nil
        identity = nil
    }

    // --- [REVEAL]

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        revealRequestedRange()
    }

    override func editorDidChange() { revealRequestedRange() }

    func revealRequestedRange() {
        guard let identity else { return }
        actions?.reveal(in: self, for: identity)
    }

    // --- [FORMATTING]

    func toggleFontTrait(_ trait: NSFontTraitMask) {
        guard let ranges = rangesForUserCharacterAttributeChange else { return }
        let manager = NSFontManager.shared
        let fallback = font ?? .systemFont(ofSize: NSFont.systemFontSize)
        let native: NSAttributedString = textContentStorage?.textStorage ?? attributedString()
        let selected = ranges.map(\.rangeValue).filter { range in range.length > 0 }
        let allStyled =
            if selected.isEmpty {
                manager.traits(of: typingAttributes[.font] as? NSFont ?? fallback).contains(trait)
            } else {
                selected.allSatisfy { range in
                    var styled = true
                    unsafe native.enumerateAttribute(.font, in: range) { value, _, stop in
                        styled = manager.traits(of: value as? NSFont ?? fallback).contains(trait)
                        if !styled { unsafe stop.pointee = true }
                    }
                    return styled
                }
            }
        let previousTarget = manager.target
        let previousAction = manager.action
        manager.target = self
        manager.action = #selector(NSText.changeFont(_:))
        defer {
            manager.action = previousAction
            manager.target = previousTarget
        }
        let sender = NSMenuItem()
        sender.tag = Int(trait.rawValue)
        if allStyled { manager.removeFontTrait(sender) } else { manager.addFontTrait(sender) }
    }
}

// --- [OPERATIONS] ------------------------------------------------------------------------

extension String {
    fileprivate func containsEditorRange(_ range: NSRange) -> Bool {
        let length = utf16.count
        return range.location >= 0 && range.location <= length && range.length >= 0
            && range.length <= length - range.location && Range(range, in: self) != nil
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct PlainTextEditor: View {
    @FocusState private var isFocused: Bool
    @Binding private var text: String
    @State private var localSelection: TextSelection?
    private let title: LocalizedStringResource
    private let prompt: Text?
    private let validation: FieldValidation?
    private let selection: Binding<TextSelection?>?
    private let commandReturn: (() -> Void)?

    public init(
        _ title: LocalizedStringResource,
        text: Binding<String>,
        selection: Binding<TextSelection?>? = nil,
        prompt: Text? = nil,
        validation: FieldValidation? = nil,
        onCommandReturn: (() -> Void)? = nil,
    ) {
        self.title = title
        _text = text
        self.selection = selection
        self.prompt = prompt
        self.validation = validation
        commandReturn = onCommandReturn
    }

    public var body: some View {
        FieldFrame(validation: validation, focused: isFocused) {
            TextEditor(text: $text, selection: selection ?? $localSelection)
                .scrollContentBackground(.hidden)
                .accessibilityLabel(title)
                .focused($isFocused)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty, let prompt {
                        prompt
                            .foregroundStyle(.secondary)
                            .padding(.top, 1)
                            .padding(.leading, 5)
                            .accessibilityHidden(true)
                            .allowsHitTesting(false)
                    }
                }
                .onKeyPress(.return, phases: .down) { key in
                    guard key.modifiers == .command, let commandReturn else { return .ignored }
                    commandReturn()
                    return .handled
                }
        }
    }
}

public struct RichTextEditor: View {
    public struct RevealRequest: Equatable, Sendable {
        private let repeatID: UUID?
        public let range: NSRange

        public init(_ range: NSRange, repeatID: UUID? = nil) {
            self.range = range
            self.repeatID = repeatID
        }
    }

    @State private var actions = RichTextActions()
    private let source: EditorSource<NSAttributedString>
    private let title: LocalizedStringResource
    private let selection: Binding<NSRange>?
    private let reveal: RevealRequest?

    public init(
        _ title: LocalizedStringResource,
        text: EditableField<NSAttributedString>,
        selection: Binding<NSRange>? = nil,
        reveal: RevealRequest? = nil,
    ) {
        self.title = title
        source = .document(text)
        self.selection = selection
        self.reveal = reveal
    }

    public var body: some View {
        let text = source.value
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                formatButton(Text("Bold", bundle: .module), symbol: "bold") { editor in editor.toggleFontTrait(.boldFontMask) }
                formatButton(Text("Italic", bundle: .module), symbol: "italic") { editor in editor.toggleFontTrait(.italicFontMask) }
                formatButton(Text("Underline", bundle: .module), symbol: "underline") { editor in editor.underline(nil) }
                formatButton(Text("Format List", bundle: .module), symbol: "list.bullet") { editor in editor.orderFrontListPanel(nil) }
                formatButton(Text("Edit link", bundle: .module), symbol: "link") { editor in editor.orderFrontLinkPanel(nil) }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .disabled(text == nil)
            RichTextSurface(title: title, content: source, text: text, selection: selection, reveal: reveal, actions: actions)
                .id(source.id)
        }
    }

    private func formatButton(_ title: Text, symbol: String, action: @escaping (RichTextView) -> Void) -> some View {
        Button {
            guard let editor = actions.editor, editor.hasCurrentDocument, editor.isEditable, !editor.hasMarkedText(), editor.acceptsFirstResponder,
                let window = unsafe editor.window, window.isKeyWindow,
                window.makeFirstResponder(editor), window.isKeyWindow, window.firstResponder === editor
            else { return }
            action(editor)
        } label: {
            Label {
                title
            } icon: {
                Image(systemName: symbol)
            }
        }
    }
}

private struct RichTextSurface: NSViewRepresentable {
    let title: LocalizedStringResource
    let content: EditorSource<NSAttributedString>
    let text: NSAttributedString?
    let selection: Binding<NSRange>?
    let reveal: RichTextEditor.RevealRequest?
    let actions: RichTextActions

    func makeCoordinator() -> RichTextActions { actions }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = RichTextScrollView()
        let editor = RichTextView(usingTextLayoutManager: true)
        scroll.hasVerticalScroller = true
        editor.autoresizingMask = [.width]
        editor.textLayoutManager?.textContainer?.widthTracksTextView = true
        editor.isVerticallyResizable = true
        editor.isRichText = true
        editor.allowsUndo = false
        editor.usesFindBar = true
        editor.delegate = editor
        context.coordinator.editor = editor
        scroll.documentView = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? RichTextView else { return }
        var localized = title
        localized.locale = context.environment.locale
        editor.setAccessibilityLabel(String(localized: localized))
        editor.update(content, selection: selection, reveal: reveal, actions: context.coordinator, editable: text != nil && context.environment.isEnabled)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: RichTextActions) {
        guard let editor = scroll.documentView as? RichTextView else { return }
        editor.disconnect()
        if coordinator.editor === editor { coordinator.editor = nil }
    }
}
