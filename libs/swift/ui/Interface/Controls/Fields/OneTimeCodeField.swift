import AppKit
public import Foundation
public import SwiftUI

// --- [MODELS] ----------------------------------------------------------------------------

public struct OneTimeCodeFormat: Equatable, Sendable {
    // --- [FORMAT]

    public let length: Int
    public let allowed: CharacterSet

    public init(length: Int = 6, allowed: CharacterSet = CharacterSet(charactersIn: "0123456789")) {
        self.length = max(1, length)
        self.allowed = allowed
    }

    // --- [NORMALIZATION]

    private static let digits = Self().allowed

    public func normalized(_ candidate: String) -> String {
        let accepted = candidate.lazy.filter { character in character.unicodeScalars.allSatisfy(allowed.contains) }
        guard allowed == Self.digits else { return String(String(accepted).prefix(length)) }
        var digits = ""
        for digit in accepted {
            digits.append(digit)
            if digits.utf8.count == length { break }
        }
        return digits
    }
}

// --- [COMPOSITION] -----------------------------------------------------------------------

public struct OneTimeCodeField: View {
    @State private var editor = OneTimeCodeEditor.Coordinator()
    @Binding private var code: String
    private let title: LocalizedStringResource
    private let format: OneTimeCodeFormat
    private let validation: FieldValidation?
    private let onComplete: (String) -> Void

    public init(
        text: Binding<String>,
        title: LocalizedStringResource? = nil,
        format: OneTimeCodeFormat = .init(),
        validation: FieldValidation? = nil,
        onComplete: @escaping (String) -> Void = { _ in },
    ) {
        self.title = title ?? LocalizedStringResource("One-time code", bundle: #bundle)
        _code = text
        self.format = format
        self.validation = validation
        self.onComplete = onComplete
    }

    public var body: some View {
        let source = OneTimeCodeEditor.Source(code: $code, format: format, onComplete: onComplete)
        let error: Text? = if case .invalid(let caption) = validation { caption } else { nil }
        FieldFrame(validation: validation) {
            OneTimeCodeEditor(title: title, source: source, coordinator: editor)
                .accessibilityCustomContent(AccessibilityCustomContentKey(LocalizedStringResource("Error", bundle: #bundle)), error, importance: .high)
        }
        .onChange(of: source.input, initial: true) { editor.readBinding(source) }
    }
}

private struct OneTimeCodeEditor: NSViewRepresentable {
    // --- [BINDING]

    struct Source {
        @Binding var code: String
        let format: OneTimeCodeFormat
        let onComplete: (String) -> Void

        var input: Input { Input(text: code, format: format) }
    }

    struct Input: Equatable {
        let text: String
        let format: OneTimeCodeFormat

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.format == rhs.format && lhs.text.utf16.elementsEqual(rhs.text.utf16)
        }
    }

    struct Snapshot {
        let input: Input
        let text: String

        var isComplete: Bool { input.text.utf16.elementsEqual(text.utf16) && text.count == input.format.length }
    }

    let title: LocalizedStringResource
    let source: Source
    let coordinator: Coordinator

    // --- [FIELD]

    func makeCoordinator() -> Coordinator { coordinator }

    func makeNSView(context: Context) -> NSTextField {
        let cell = OneTimeCodeCell(textCell: "")
        cell.usesSingleLineMode = true
        cell.isScrollable = true
        cell.allowsUndo = true
        let field = NSTextField(string: "")
        field.cell = cell
        field.contentType = .oneTimeCode
        field.allowsWritingTools = false
        field.isAutomaticTextCompletionEnabled = false
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        context.coordinator.attach(to: field, editor: cell.editor)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        var localized = title
        localized.locale = context.environment.locale
        let label = String(localized: localized)
        field.setAccessibilityLabel(label)
        field.placeholderString = label
        context.coordinator.update(source, isEnabled: context.environment.isEnabled)
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        coordinator.detach(field)
    }

    // --- [EDITING]

    @MainActor
    final class Coordinator {
        // --- [LIFECYCLE]

        private weak var field: NSTextField?
        private weak var editor: OneTimeCodeTextView?
        private var observers: [NotificationCenter.ObservationToken] = []
        private var source: Source?
        private var accepted: Snapshot?
        private var synchronized: Snapshot?
        private var updating = false

        func attach(to field: NSTextField, editor: OneTimeCodeTextView) {
            self.field = field
            self.editor = editor
            synchronized = nil
            let center = NotificationCenter.default
            observers = [
                center.addObserver(of: field, for: .textDidChange) { [weak self] message in
                    self?.publish(control: message.control, editor: message.fieldEditor)
                },
                center.addObserver(of: field, for: .textDidEndEditing) { [weak self] message in
                    self?.publish(control: message.control, editor: message.fieldEditor)
                },
            ]
        }

        func detach(_ field: NSTextField) {
            guard field === self.field else { return }
            observers.removeAll()
            self.field = nil
            editor = nil
            source = nil
            synchronized = nil
        }

        func update(_ source: Source, isEnabled: Bool) {
            self.source = source
            editor?.format = source.format
            let wasUpdating = updating
            updating = true
            defer { updating = wasUpdating }
            if let field, field.isEnabled != isEnabled { field.isEnabled = isEnabled }
            synchronize(snapshot(for: source.input))
        }

        // --- [ACCEPTANCE]

        func readBinding(_ source: Source) {
            let input = source.input
            guard !updating, input != accepted?.input else { return }
            resolve(source, input: input, proposal: snapshot(for: input).text)
        }

        private func publish(control: NSControl, editor: NSText) {
            guard !updating, let field, control === field, field.isEnabled, let source,
                let editor = editor as? OneTimeCodeTextView, editor === self.editor, !editor.hasMarkedText()
            else { return }
            let input = source.input
            let proposal: String
            if let synchronized, synchronized.input == input {
                let draft = editor.string
                proposal = draft.utf16.elementsEqual(synchronized.text.utf16) ? synchronized.text : source.format.normalized(draft)
            } else {
                proposal = snapshot(for: input).text
            }
            resolve(source, input: input, proposal: proposal)
        }

        private func resolve(_ source: Source, input: Input, proposal: String) {
            updating = true
            let next: Snapshot
            if input.text.utf16.elementsEqual(proposal.utf16) {
                next = Snapshot(input: input, text: proposal)
            } else {
                source.code = proposal
                let actual = source.input
                next = actual.text.utf16.elementsEqual(proposal.utf16) ? Snapshot(input: actual, text: proposal) : snapshot(for: actual)
            }
            let completed = accepted?.input.format == next.input.format && accepted?.isComplete == false && next.isComplete
            accepted = next
            synchronize(next)
            updating = false
            if completed { source.onComplete(next.text) }
        }

        private func snapshot(for input: Input) -> Snapshot {
            if let accepted, accepted.input == input { return accepted }
            if let synchronized, synchronized.input == input { return synchronized }
            return Snapshot(input: input, text: input.format.normalized(input.text))
        }

        // --- [EDITOR]

        private func synchronize(_ snapshot: Snapshot) {
            guard let field else { return }
            let editor = field.currentEditor() as? NSTextView
            guard editor?.hasMarkedText() != true else { return }
            synchronized = snapshot
            let value = snapshot.text
            guard let editor else {
                if !field.stringValue.utf16.elementsEqual(value.utf16) { field.stringValue = value }
                return
            }
            let draft = editor.string
            guard !draft.utf16.elementsEqual(value.utf16) else { return }
            let selection = editor.selectedRange()
            let undo = editor.undoManager
            undo?.disableUndoRegistration()
            defer { undo?.enableUndoRegistration() }
            let fullRange = NSRange(location: 0, length: draft.utf16.count)
            if editor.performValidatedReplacement(in: fullRange, with: NSAttributedString(string: value)) {
                editor.setSelectedRange(Range(selection, in: value) == nil ? NSRange(location: value.utf16.count, length: 0) : selection)
                field.validateEditing()
            } else {
                _ = field.abortEditing()
                field.stringValue = value
            }
        }
    }
}

private final class OneTimeCodeCell: NSTextFieldCell {
    // --- [EDITOR]

    let editor = OneTimeCodeTextView(usingTextLayoutManager: true)

    override func fieldEditor(for _: NSView) -> NSTextView? {
        editor.isFieldEditor = true
        return editor
    }

    override func setUpFieldEditorAttributes(_ text: NSText) -> NSText {
        let configured = super.setUpFieldEditorAttributes(text)
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.smartInsertDeleteEnabled = false
        editor.inlinePredictionType = .no
        return configured
    }
}

private final class OneTimeCodeTextView: NSTextView {
    var format = OneTimeCodeFormat()

    override func insertText(_ value: Any, replacementRange: NSRange) {
        let insertion = (value as? NSAttributedString)?.string ?? (value as? String)
        let range =
            switch (replacementRange.location, hasMarkedText()) {
                case (NSNotFound, true): markedRange()
                case (NSNotFound, false): rangeForUserTextChange
                default: replacementRange
            }
        guard let insertion, let edit = normalizedEdit(in: range, inserting: insertion) else {
            super.insertText(value, replacementRange: replacementRange)
            return
        }
        if hasMarkedText() || !edit.text.utf16.elementsEqual(string.utf16) {
            super.insertText(edit.text, replacementRange: NSRange(location: 0, length: string.utf16.count))
        }
        if edit.text.utf16.elementsEqual(string.utf16) { setSelectedRange(edit.selection) }
    }

    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard !hasMarkedText(), type == .string, let insertion = pasteboard.string(forType: type),
            let edit = normalizedEdit(in: rangeForUserTextChange, inserting: insertion)
        else { return super.readSelection(from: pasteboard, type: type) }
        if !edit.text.utf16.elementsEqual(string.utf16) {
            breakUndoCoalescing()
            let fullRange = NSRange(location: 0, length: string.utf16.count)
            guard performValidatedReplacement(in: fullRange, with: NSAttributedString(string: edit.text)) else { return false }
        }
        if edit.text.utf16.elementsEqual(string.utf16) { setSelectedRange(edit.selection) }
        return true
    }

    private func normalizedEdit(in range: NSRange, inserting text: String) -> (text: String, selection: NSRange)? {
        let original = string as NSString
        guard (0...original.length).contains(range.location), (0...(original.length - range.location)).contains(range.length) else { return nil }
        let draft = original.replacingCharacters(in: range, with: text)
        let value = format.normalized(draft)
        guard !value.utf16.elementsEqual(draft.utf16) else { return nil }
        let end = value.utf16.count
        guard NSMaxRange(range) < original.length else { return (value, NSRange(location: end, length: 0)) }
        let prefix = (draft as NSString).substring(to: range.location + text.utf16.count)
        let offset = min(end, format.normalized(prefix).utf16.count)
        guard offset < end else { return (value, NSRange(location: end, length: 0)) }
        let character = (value as NSString).rangeOfComposedCharacterSequence(at: offset)
        let caret = offset == character.location ? offset : NSMaxRange(character)
        return (value, NSRange(location: caret, length: 0))
    }
}
