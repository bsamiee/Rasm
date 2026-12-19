internal import AppKit
internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Binding where Value: Equatable { @MainActor func commit(_ value: Value) { (value != wrappedValue ? self : nil)?.wrappedValue = value } }

extension NSRange {
    func clamped(to text: String) -> Self {
        let storage = text as NSString
        let count = storage.length
        let start = min(max(0, location), count)
        let bounded = Self(location: start, length: min(max(0, length), count - start))
        return switch (bounded.length, start < count) {
        case (0, true): Self(location: storage.rangeOfComposedCharacterSequence(at: start).location, length: 0)
        case (0, false): bounded
        default: storage.rangeOfComposedCharacterSequences(for: bounded)
        }
    }
}

extension NSTextView {
    func configureEditing(autocorrection: Bool = false, writingTools: NSWritingToolsBehavior = .none, nativeUndo: Bool = true) {
        writingToolsBehavior = writingTools
        isAutomaticSpellingCorrectionEnabled = autocorrection
        isAutomaticQuoteSubstitutionEnabled = autocorrection
        isAutomaticDashSubstitutionEnabled = autocorrection
        isAutomaticTextReplacementEnabled = autocorrection
        isContinuousSpellCheckingEnabled = autocorrection
        allowsUndo = nativeUndo
    }
}

extension NSTextField {
    func configureSingleLine() {
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingTail
        allowsEditingTextAttributes = false
        cell?.wraps = false
        cell?.isScrollable = true
    }

    func fittedSize(_ proposal: ProposedViewSize, minimumWidth: CGFloat) -> CGSize {
        let measured = cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)) ?? intrinsicContentSize
        let height = font.map { ceil($0.ascender - $0.descender + $0.leading) } ?? 0
        return CGSize(width: max(1, proposal.width ?? max(minimumWidth, ceil(measured.width) + 4)), height: max(1, ceil(measured.height), height))
    }
}

// --- [NATIVE_FIELDS] -------------------------------------------------------------------

struct NativeFieldCommands: Sendable {
    var onSubmit: (@MainActor (_ isShifted: Bool) -> Bool)?
    var onCancel: (@MainActor () -> Bool)?
    var onMove: (@MainActor (_ steps: Int, NSEvent.ModifierFlags) -> Bool)?
    var onDeleteWhenEmpty: (@MainActor () -> Bool)?
    var onAdjustableStep: (@MainActor (Int) -> Void)?
}

@MainActor final class ControlledTextField: NSTextField {
    var onFocusDidChange: (@MainActor (Bool) -> Void)?
    var onAdjustableStep: (@MainActor (Int) -> Void)?
    var initiallyFocused = false
    private var didApplyInitialFocus = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureSingleLine()
    }

    required init?(coder _: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        switch (initiallyFocused && !didApplyInitialFocus && isEnabled, unsafe window) {
        case (true, let host?): didApplyInitialFocus = FocusTrap.focus(self, in: host)
        default: break
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        (accepted ? onFocusDidChange : nil)?(true)
        return accepted
    }

    override func accessibilityPerformIncrement() -> Bool {
        onAdjustableStep.map { step in
            step(1)
            return true
        } ?? super.accessibilityPerformIncrement()
    }

    override func accessibilityPerformDecrement() -> Bool {
        onAdjustableStep.map { step in
            step(-1)
            return true
        } ?? super.accessibilityPerformDecrement()
    }
}

@MainActor struct NativeSingleLineField: NSViewRepresentable {
    @Binding var text: String
    let accessibilityLabel: String
    var accessibilitySubrole: NSAccessibility.Subrole?
    var font: NSFont
    var textColor: NSColor
    var alignment: NSTextAlignment = .natural
    var contentType: NSTextContentType?
    var disableAutocorrection = false
    var disableWritingTools = false
    var isEnabled = true
    var initiallyFocused = false
    @Binding var isFocused: Bool
    var isComposing: Binding<Bool>?
    var commands = NativeFieldCommands()

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NativeSingleLineField
        weak var textField: ControlledTextField?
        var isUpdatingFromSwiftUI = false

        init(parent: NativeSingleLineField) { self.parent = parent }

        var activeFieldEditor: NSTextView? { textField?.currentEditor() as? NSTextView }

        var hasMarkedText: Bool { activeFieldEditor?.hasMarkedText() == true }

        func synchronize(_ field: NSTextField) {
            let canonical = parent.text
            let replacement = !hasMarkedText && field.stringValue != canonical ? canonical : nil
            replacement.map { value in
                isUpdatingFromSwiftUI = true
                defer { isUpdatingFromSwiftUI = false }
                let editor = activeFieldEditor
                let selection = editor?.selectedRange().clamped(to: value)
                field.stringValue = value
                selection.map { editor?.setSelectedRange($0) }
            }
        }

        func controlTextDidBeginEditing(_: Notification) {
            activeFieldEditor?.configureEditing(autocorrection: !parent.disableAutocorrection, writingTools: parent.disableWritingTools ? .none : .default)
            updateFocus(true)
        }

        func controlTextDidChange(_: Notification) { publishEdit(composing: hasMarkedText) }

        func controlTextDidEndEditing(_: Notification) {
            publishEdit(composing: false)
            updateFocus(false)
        }

        private func publishEdit(composing: Bool) {
            let editor = isUpdatingFromSwiftUI ? nil : textField
            (editor == nil ? nil : parent.isComposing)?.commit(composing)
            (composing ? nil : editor).map { field in
                parent.$text.commit(field.stringValue)
                synchronize(field)
            }
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch textView.hasMarkedText() {
            case true: return false
            case false:
                parent.isComposing?.commit(false)
                let modifiers = NSEvent.modifierFlags.intersection([.command, .control, .option, .shift])
                switch selector {
                case #selector(NSResponder.insertNewline(_:)): return parent.commands.onSubmit?(modifiers.contains(.shift)) ?? false
                case #selector(NSResponder.cancelOperation(_:)): return parent.commands.onCancel?() ?? false
                case #selector(NSResponder.moveUp(_:)): return parent.commands.onMove?(-1, modifiers) ?? false
                case #selector(NSResponder.moveDown(_:)): return parent.commands.onMove?(1, modifiers) ?? false
                case #selector(NSResponder.deleteBackward(_:)) where textView.string.isEmpty && textView.selectedRange().length == 0: return parent.commands.onDeleteWhenEmpty?() ?? false
                default: return false
                }
            }
        }

        func updateFocus(_ focused: Bool) { parent.$isFocused.commit(focused) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> ControlledTextField {
        let field = ControlledTextField(frame: .zero)
        field.delegate = context.coordinator
        context.coordinator.textField = field
        apply(to: field, coordinator: context.coordinator)
        return field
    }

    func updateNSView(_ field: ControlledTextField, context: Context) {
        context.coordinator.parent = self
        apply(to: field, coordinator: context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: ControlledTextField, context _: Context) -> CGSize? { field.fittedSize(proposal, minimumWidth: 20) }

    static func dismantleNSView(_ field: ControlledTextField, coordinator: Coordinator) {
        coordinator.parent.isComposing?.commit(false)
        field.delegate = nil
    }

    private func apply(to field: ControlledTextField, coordinator: Coordinator) {
        field.initiallyFocused = initiallyFocused
        field.isEnabled = isEnabled
        field.isEditable = isEnabled
        field.isSelectable = isEnabled
        field.font = font
        field.textColor = textColor
        field.alignment = alignment
        field.contentType = contentType
        (field.cell as? NSTextFieldCell)?.setWantsNotificationForMarkedText(isComposing != nil)
        field.setAccessibilityLabel(accessibilityLabel)
        field.setAccessibilitySubrole(accessibilitySubrole)
        field.onAdjustableStep = isEnabled ? commands.onAdjustableStep : nil
        field.onFocusDidChange = { [weak coordinator] focused in coordinator?.updateFocus(focused) }

        coordinator.synchronize(field)

        switch (isFocused && isEnabled, unsafe field.window) {
        case (true, let host?) where FocusRestoreStack.unwrapResponder(host.firstResponder) !== field: FocusTrap.focus(field, in: host)
        case (false, let host?) where FocusRestoreStack.unwrapResponder(host.firstResponder) === field: _ = host.makeFirstResponder(nil)
        default: break
        }
    }
}
