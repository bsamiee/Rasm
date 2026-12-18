internal import AppKit
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldMode: ~Sendable {
    case plain(Binding<String>, prompt: Text? = nil, axis: Axis = .horizontal)
    case multiline(Binding<String>, prompt: Text? = nil, lineLimit: ClosedRange<Int> = 3...8)
    case secure(Binding<String>, prompt: Text? = nil, reveal: SecretReveal = .untilResigned, copyTTL: Duration? = .seconds(30))
    case search(Binding<String>, prompt: Text? = nil, showsClearButton: Bool = true, onSubmit: @MainActor () -> Void = {})
    case numeric(
        Binding<Double>, scale: NumericScale, format: FloatingPointFormatStyle<Double> = .number, unit: Text? = nil, scrubbing: Axis? = .horizontal,
        onEditingChanged: (@MainActor (Bool) -> Void)? = nil)
    case code(Binding<String>, format: OneTimeCodeFormat = OneTimeCodeFormat(), presentation: OneTimeCodePresentation = .inline, onComplete: @MainActor (String) -> Void = { _ in })
}

public enum SecretReveal: Hashable, Sendable {
    case never
    case untilResigned
    case untilMasked
}

public enum OneTimeCodePresentation: Hashable, Sendable {
    case inline
    case segmented
}

// --- [MODELS] --------------------------------------------------------------------------

public struct OneTimeCodeFormat: Hashable, Sendable {
    public let length: Int
    public let allowed: CharacterSet

    public init(length: Int = 6, allowed: CharacterSet = CharacterSet(charactersIn: "0"..."9")) {
        self.length = max(1, length)
        self.allowed = allowed
    }

    public func normalized(_ candidate: String) -> String { String(candidate.lazy.filter { character in character.unicodeScalars.allSatisfy(allowed.contains) }.prefix(length)) }
}

public struct FieldControlMetrics: Codable, Hashable, Sendable {
    public static let standard = Self()

    public var contentSpacing: CGFloat?
    public var segmentedCellSpacing: CGFloat?
    public var segmentedCellVerticalPadding: CGFloat?

    public init(contentSpacing: CGFloat? = nil, segmentedCellSpacing: CGFloat? = nil, segmentedCellVerticalPadding: CGFloat? = nil) {
        self.contentSpacing = contentSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.segmentedCellSpacing = segmentedCellSpacing.flatMap { value in value.isFinite && value >= 0 ? value : nil }
        self.segmentedCellVerticalPadding = segmentedCellVerticalPadding.flatMap { value in value.isFinite && value >= 0 ? value : nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var fieldControlMetrics = FieldControlMetrics.standard
    @Entry var fieldReverseSubmit: (@MainActor () -> Void)?
    @Entry var fieldCompositionBinding: Binding<Bool>?
    @Entry var fieldCommandInterceptor: NativeFieldCommands?
}

extension FloatingPointFormatStyle<Double> {
    fileprivate func number(in text: String) -> Double? {
        switch Result(catching: { try parseStrategy.parse(text) }) {
        case .success(let value): value
        case .failure: Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

extension NSPasteboard.PasteboardType {
    static let concealed = Self("org.nspasteboard.ConcealedType")
    static let transient = Self("org.nspasteboard.TransientType")
}

extension NSPasteboard {
    @MainActor func writeSecret(_ secret: String, expiringAfter ttl: Duration, on clock: some Clock<Duration> = ContinuousClock()) -> Int? {
        let item = NSPasteboardItem()
        item.setString(secret, forType: .string)
        [.concealed, .transient].forEach { item.setData(Data(), forType: $0) }
        clearContents()
        let revision = writeObjects([item]) ? changeCount : nil
        let expiration = clock.now.advanced(by: ttl)
        switch (revision, ttl > .zero) {
        case (let revision?, true):
            Task {
                let elapsed = await Result { try await clock.sleep(until: expiration, tolerance: nil) }
                switch elapsed {
                case .success where changeCount == revision: clearContents()
                case .success, .failure: ()
                }
            }
        case (nil, _), (.some, false): ()
        }
        return revision
    }
}

extension View {
    public func fieldControlMetrics(_ metrics: FieldControlMetrics) -> some View { environment(\.fieldControlMetrics, metrics) }

    func fieldReverseSubmit(_ action: @escaping @MainActor () -> Void) -> some View { environment(\.fieldReverseSubmit, action) }

    func fieldComposing(_ binding: Binding<Bool>) -> some View { environment(\.fieldCompositionBinding, binding) }

    func fieldCommands(_ commands: NativeFieldCommands) -> some View { environment(\.fieldCommandInterceptor, commands) }
}

extension Binding where Value: Equatable {
    @MainActor func trackingEdits(_ field: FormFieldEvents?) -> Self {
        field.map { field in
            Self(
                get: { wrappedValue },
                set: { proposed, transaction in
                    let target = self.transaction(transaction)
                    let previous = target.wrappedValue
                    target.wrappedValue = proposed
                    (target.wrappedValue == previous ? nil : field)?.record(.change)
                })
        } ?? self
    }
}

// --- [NATIVE_FIELDS] -------------------------------------------------------------------

struct NativeFieldCommands: Sendable {
    var onSubmit: (@MainActor (_ isShifted: Bool) -> Bool)?
    var onCancel: (@MainActor () -> Bool)?
    var onMoveUp: (@MainActor (NSEvent.ModifierFlags) -> Bool)?
    var onMoveDown: (@MainActor (NSEvent.ModifierFlags) -> Bool)?
    var onDeleteWhenEmpty: (@MainActor () -> Bool)?
    var onTextChange: (@MainActor (_ text: String, _ isComposing: Bool) -> Void)?
    var onCompositionChange: (@MainActor (Bool) -> Void)?
    var onFocusChange: (@MainActor (Bool) -> Void)?
    var onAdjustableStep: (@MainActor (Int) -> Void)?
}

@MainActor final class ControlledTextField: NSTextField {
    var onFocusDidChange: (@MainActor (Bool) -> Void)?
    var onAdjustableStep: (@MainActor (Int) -> Void)?
    var initiallyFocused = false
    private var didApplyInitialFocus = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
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

    required init?(coder _: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        switch (initiallyFocused && !didApplyInitialFocus && isEnabled, unsafe window) {
        case (true, let host?):
            didApplyInitialFocus = true
            _ = host.makeFirstResponder(self)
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
        private(set) var composing = false

        init(parent: NativeSingleLineField) { self.parent = parent }

        var activeFieldEditor: NSTextView? { textField?.currentEditor() as? NSTextView }

        var hasMarkedText: Bool { activeFieldEditor?.hasMarkedText() == true }

        func updateCompositionState(_ next: Bool) {
            let changed = composing != next
            composing = next
            switch changed {
            case true:
                parent.isComposing?.wrappedValue = next
                parent.commands.onCompositionChange?(next)
            case false: break
            }
        }

        func controlTextDidBeginEditing(_: Notification) {
            switch activeFieldEditor {
            case let editor?:
                editor.writingToolsBehavior = parent.disableWritingTools ? .none : .default
                let auto = !parent.disableAutocorrection
                editor.isAutomaticSpellingCorrectionEnabled = auto
                editor.isAutomaticQuoteSubstitutionEnabled = auto
                editor.isAutomaticDashSubstitutionEnabled = auto
                editor.isAutomaticTextReplacementEnabled = auto
                editor.isContinuousSpellCheckingEnabled = auto
            case nil: break
            }
            updateFocus(true)
        }

        func controlTextDidChange(_: Notification) {
            switch (isUpdatingFromSwiftUI, textField) {
            case (false, let field?):
                let wasComposing = composing
                let activeComposition = hasMarkedText
                updateCompositionState(activeComposition)
                let current = field.stringValue
                switch current != parent.text || (wasComposing && !activeComposition) {
                case true: parent.text = current
                case false: break
                }
                let canonical = parent.text
                switch (!activeComposition && field.stringValue != canonical) {
                case true:
                    isUpdatingFromSwiftUI = true
                    let editor = activeFieldEditor
                    let previousSelection = editor?.selectedRange()
                    field.stringValue = canonical
                    switch (editor, previousSelection) {
                    case (let editor?, let range?):
                        let length = (canonical as NSString).length
                        let start = min(max(0, range.location), length)
                        let span = min(max(0, range.length), length - start)
                        editor.setSelectedRange(NSRange(location: start, length: span))
                    default: break
                    }
                    isUpdatingFromSwiftUI = false
                case false: break
                }
                parent.commands.onTextChange?(canonical, activeComposition)
            default: break
            }
        }

        func controlTextDidEndEditing(_: Notification) {
            let wasComposing = composing
            updateCompositionState(false)
            switch textField {
            case let field?:
                let settled = field.stringValue
                switch settled == parent.text {
                case false: parent.text = settled
                case true: break
                }
                (wasComposing ? parent.commands.onTextChange : nil)?(settled, false)
            case nil: break
            }
            updateFocus(false)
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch textView.hasMarkedText() {
            case true: return false
            case false:
                updateCompositionState(false)
                let modifiers = NSEvent.modifierFlags.intersection([.command, .control, .option, .shift])
                switch selector {
                case #selector(NSResponder.insertNewline(_:)):
                    return parent.commands.onSubmit?(modifiers.contains(.shift)) ?? false
                case #selector(NSResponder.cancelOperation(_:)):
                    return parent.commands.onCancel?() ?? false
                case #selector(NSResponder.moveUp(_:)):
                    return parent.commands.onMoveUp?(modifiers) ?? false
                case #selector(NSResponder.moveDown(_:)):
                    return parent.commands.onMoveDown?(modifiers) ?? false
                case #selector(NSResponder.deleteBackward(_:)) where textView.string.isEmpty && textView.selectedRange().length == 0:
                    return parent.commands.onDeleteWhenEmpty?() ?? false
                default: return false
                }
            }
        }

        func updateFocus(_ focused: Bool) {
            switch parent.isFocused == focused {
            case false: parent.isFocused = focused
            case true: break
            }
            parent.commands.onFocusChange?(focused)
        }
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

    func sizeThatFits(_ proposal: ProposedViewSize, nsView field: ControlledTextField, context _: Context) -> CGSize? {
        let measured = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)) ?? NSSize(width: 44, height: 17)
        let lineHeight = max(ceil(measured.height), ceil((field.font?.ascender ?? 12) - (field.font?.descender ?? -3) + (field.font?.leading ?? 1)))
        let width = proposal.width ?? max(20, ceil(measured.width) + 4)
        return CGSize(width: max(1, width), height: max(1, lineHeight))
    }

    static func dismantleNSView(_ field: ControlledTextField, coordinator: Coordinator) {
        coordinator.updateCompositionState(false)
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
        field.setAccessibilityLabel(accessibilityLabel)
        field.setAccessibilitySubrole(accessibilitySubrole)
        field.onAdjustableStep = isEnabled ? commands.onAdjustableStep : nil
        field.onFocusDidChange = { [weak coordinator] focused in coordinator?.updateFocus(focused) }

        switch (!coordinator.hasMarkedText && field.stringValue != text) {
        case true:
            coordinator.isUpdatingFromSwiftUI = true
            let editor = coordinator.activeFieldEditor
            let previousSelection = editor?.selectedRange()
            field.stringValue = text
            switch (editor, previousSelection) {
            case (let editor?, let range?):
                let length = (text as NSString).length
                let start = min(max(0, range.location), length)
                let span = min(max(0, range.length), length - start)
                editor.setSelectedRange(NSRange(location: start, length: span))
            default: break
            }
            coordinator.isUpdatingFromSwiftUI = false
        case false: break
        }

        switch (isFocused, isEnabled, unsafe field.window) {
        case (true, true, let host?) where host.firstResponder !== field && host.firstResponder !== field.currentEditor():
            _ = host.makeFirstResponder(field)
        case (false, _, let host?) where host.firstResponder === field || host.firstResponder === field.currentEditor():
            _ = host.makeFirstResponder(nil)
        default: break
        }
    }
}

@MainActor private final class SecureRevealContainerView: NSView {
    let maskedField = NSSecureTextField(frame: .zero)
    let plainField = NSTextField(frame: .zero)
    let sharedUndoManager: UndoManager = {
        let manager = UndoManager()
        manager.groupsByEvent = false
        return manager
    }()

    var isRevealed = false { didSet { updateFieldVisibility() } }
    var initiallyFocused = false
    private var didApplyInitialFocus = false
    var onPerformUndo: (@MainActor () -> Bool)?
    var onPerformRedo: (@MainActor () -> Bool)?

    override var undoManager: UndoManager? { sharedUndoManager }

    var activeField: NSTextField { isRevealed ? plainField : maskedField }

    var activeEditor: NSTextView? { activeField.currentEditor() as? NSTextView }

    var hasMarkedText: Bool { activeEditor?.hasMarkedText() == true }

    var ownsFirstResponder: Bool {
        let responder = (unsafe window)?.firstResponder
        return responder === maskedField || responder === plainField || responder === maskedField.currentEditor() || responder === plainField.currentEditor()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        [maskedField, plainField].forEach { field in
            field.isBordered = false
            field.isBezeled = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.usesSingleLineMode = true
            field.lineBreakMode = .byTruncatingTail
            field.allowsEditingTextAttributes = false
            field.cell?.wraps = false
            field.cell?.isScrollable = true
            addSubview(field)
        }
        updateFieldVisibility()
    }

    required init?(coder _: NSCoder) { nil }

    override func layout() {
        super.layout()
        maskedField.frame = bounds
        plainField.frame = bounds
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        switch (initiallyFocused && !didApplyInitialFocus && activeField.isEnabled, unsafe window) {
        case (true, let host?):
            didApplyInitialFocus = true
            _ = host.makeFirstResponder(activeField)
        default: break
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch (ownsFirstResponder && !hasMarkedText, modifiers, event.charactersIgnoringModifiers?.lowercased()) {
        case (true, [.command], "z"): return onPerformUndo?() ?? super.performKeyEquivalent(with: event)
        case (true, [.command, .shift], "z"): return onPerformRedo?() ?? super.performKeyEquivalent(with: event)
        default: return super.performKeyEquivalent(with: event)
        }
    }

    private func updateFieldVisibility() {
        maskedField.isHidden = isRevealed
        plainField.isHidden = !isRevealed
    }
}

@MainActor private struct SecureRevealFieldHost: NSViewRepresentable {
    @Binding var text: String
    @Binding var isRevealed: Bool
    @Binding var isFocused: Bool
    var isComposing: Binding<Bool>?
    let accessibilityLabel: String
    let font: NSFont
    let textColor: NSColor
    let isEnabled: Bool
    let initiallyFocused: Bool
    let onSubmit: @MainActor () -> Void

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: SecureRevealFieldHost
        weak var container: SecureRevealContainerView?
        var historyValue: String
        var historySelection: NSRange
        var isApplyingProgrammatic = false
        var lastAppliedReveal: Bool
        private(set) var composing = false

        init(parent: SecureRevealFieldHost) {
            self.parent = parent
            historyValue = parent.text
            historySelection = NSRange(location: (parent.text as NSString).length, length: 0)
            lastAppliedReveal = parent.isRevealed
        }

        private func updateComposition(_ next: Bool) {
            switch composing == next {
            case false:
                composing = next
                parent.isComposing?.wrappedValue = next
            case true: break
            }
        }

        func controlTextDidBeginEditing(_: Notification) {
            switch container?.activeEditor {
            case let editor?:
                editor.writingToolsBehavior = .none
                editor.isAutomaticSpellingCorrectionEnabled = false
                editor.isAutomaticQuoteSubstitutionEnabled = false
                editor.isAutomaticDashSubstitutionEnabled = false
                editor.isAutomaticTextReplacementEnabled = false
                editor.isContinuousSpellCheckingEnabled = false
            case nil: break
            }
            updateFocus(true)
        }

        func controlTextDidChange(_ notification: Notification) {
            switch (isApplyingProgrammatic, notification.object as? NSTextField, container) {
            case (false, let field?, let container?):
                let activeComposition = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
                updateComposition(activeComposition)
                let currentText = field.stringValue
                let currentSelection = (field.currentEditor() as? NSTextView)?.selectedRange() ?? NSRange(location: (currentText as NSString).length, length: 0)
                switch (!activeComposition && currentText != historyValue) {
                case true:
                    let previousText = historyValue
                    let previousSelection = historySelection
                    registerUndo(from: previousText, selection: previousSelection, to: currentText, nextSelection: currentSelection, in: container)
                    historyValue = currentText
                    historySelection = currentSelection
                case false: historySelection = currentSelection
                }
                let sibling = field === container.maskedField ? container.plainField : container.maskedField
                sibling.stringValue = currentText
                switch currentText == parent.text {
                case false: parent.text = currentText
                case true: break
                }
            default: break
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            updateComposition(false)
            switch (notification.object as? NSTextField, container) {
            case (let field?, let container?):
                historySelection = (field.currentEditor() as? NSTextView)?.selectedRange() ?? historySelection
                let settled = field.stringValue
                switch settled == parent.text {
                case false: parent.text = settled
                case true: break
                }
                switch container.ownsFirstResponder {
                case false: updateFocus(false)
                case true: break
                }
            default: updateFocus(false)
            }
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch textView.hasMarkedText() {
            case true: return false
            case false:
                updateComposition(false)
                switch selector {
                case #selector(NSResponder.insertNewline(_:)):
                    parent.onSubmit()
                    return true
                default: return false
                }
            }
        }

        private func registerUndo(from previous: String, selection previousSelection: NSRange, to current: String, nextSelection: NSRange, in container: SecureRevealContainerView) {
            let manager = container.sharedUndoManager
            manager.beginUndoGrouping()
            manager.registerUndo(withTarget: self) { target in
                target.applyUndoTransition(to: previous, selection: previousSelection, reverseText: current, reverseSelection: nextSelection)
            }
            manager.endUndoGrouping()
        }

        private func applyUndoTransition(to targetText: String, selection targetSelection: NSRange, reverseText: String, reverseSelection: NSRange) {
            switch container {
            case let container?:
                isApplyingProgrammatic = true
                registerUndo(from: targetText, selection: targetSelection, to: reverseText, nextSelection: reverseSelection, in: container)
                container.maskedField.stringValue = targetText
                container.plainField.stringValue = targetText
                historyValue = targetText
                historySelection = clamped(targetSelection, in: targetText)
                container.activeEditor?.setSelectedRange(historySelection)
                parent.text = targetText
                isApplyingProgrammatic = false
            case nil: break
            }
        }

        func performUndo() -> Bool {
            switch container?.sharedUndoManager.canUndo == true {
            case true:
                container?.sharedUndoManager.undo()
                return true
            case false: return false
            }
        }

        func performRedo() -> Bool {
            switch container?.sharedUndoManager.canRedo == true {
            case true:
                container?.sharedUndoManager.redo()
                return true
            case false: return false
            }
        }

        func transitionReveal(to revealed: Bool, in container: SecureRevealContainerView) {
            switch (revealed == lastAppliedReveal, container.hasMarkedText) {
            case (true, _): break
            case (false, true):
                parent.isRevealed = lastAppliedReveal
            case (false, false):
                let wasFocused = container.ownsFirstResponder
                let capturedRange = container.activeEditor?.selectedRange() ?? historySelection
                let currentText = container.activeField.stringValue
                lastAppliedReveal = revealed
                container.isRevealed = revealed
                isApplyingProgrammatic = true
                let target = container.activeField
                target.stringValue = currentText
                let restored = clamped(capturedRange, in: currentText)
                historySelection = restored
                switch (wasFocused, unsafe container.window) {
                case (true, let host?):
                    _ = host.makeFirstResponder(target)
                    (target.currentEditor() as? NSTextView)?.setSelectedRange(restored)
                default: break
                }
                isApplyingProgrammatic = false
            }
        }

        private func clamped(_ range: NSRange, in text: String) -> NSRange {
            let length = (text as NSString).length
            let location = min(max(0, range.location), length)
            let span = min(max(0, range.length), length - location)
            return NSRange(location: location, length: span)
        }

        private func updateFocus(_ focused: Bool) {
            switch parent.isFocused == focused {
            case false: parent.isFocused = focused
            case true: break
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> SecureRevealContainerView {
        let container = SecureRevealContainerView(frame: .zero)
        context.coordinator.container = container
        container.maskedField.delegate = context.coordinator
        container.plainField.delegate = context.coordinator
        container.onPerformUndo = { [weak coordinator = context.coordinator] in coordinator?.performUndo() ?? false }
        container.onPerformRedo = { [weak coordinator = context.coordinator] in coordinator?.performRedo() ?? false }
        container.isRevealed = isRevealed
        apply(to: container, coordinator: context.coordinator)
        return container
    }

    func updateNSView(_ container: SecureRevealContainerView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.transitionReveal(to: isRevealed, in: container)
        apply(to: container, coordinator: context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView container: SecureRevealContainerView, context _: Context) -> CGSize? {
        let field = container.activeField
        let measured = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)) ?? NSSize(width: 44, height: 17)
        let lineHeight = max(ceil(measured.height), ceil((field.font?.ascender ?? 12) - (field.font?.descender ?? -3) + (field.font?.leading ?? 1)))
        let width = proposal.width ?? max(44, ceil(measured.width) + 4)
        return CGSize(width: max(1, width), height: max(1, lineHeight))
    }

    static func dismantleNSView(_ container: SecureRevealContainerView, coordinator: Coordinator) {
        coordinator.parent.isComposing?.wrappedValue = false
        container.maskedField.delegate = nil
        container.plainField.delegate = nil
    }

    private func apply(to container: SecureRevealContainerView, coordinator: Coordinator) {
        container.initiallyFocused = initiallyFocused
        [container.maskedField, container.plainField].forEach { field in
            field.isEnabled = isEnabled
            field.isEditable = isEnabled
            field.isSelectable = isEnabled
            field.font = font
            field.textColor = textColor
            field.setAccessibilityLabel(accessibilityLabel)
        }

        switch (!container.hasMarkedText && container.activeField.stringValue != text) {
        case true:
            coordinator.isApplyingProgrammatic = true
            let previousSelection = container.activeEditor?.selectedRange()
            container.maskedField.stringValue = text
            container.plainField.stringValue = text
            coordinator.historyValue = text
            switch (container.activeEditor, previousSelection) {
            case (let editor?, let range?):
                let length = (text as NSString).length
                let start = min(max(0, range.location), length)
                let span = min(max(0, range.length), length - start)
                let next = NSRange(location: start, length: span)
                coordinator.historySelection = next
                editor.setSelectedRange(next)
            default: break
            }
            coordinator.isApplyingProgrammatic = false
        case false: break
        }

        switch (isFocused, isEnabled, unsafe container.window) {
        case (true, true, let host?) where !container.ownsFirstResponder:
            _ = host.makeFirstResponder(container.activeField)
        case (false, _, let host?) where container.ownsFirstResponder:
            _ = host.makeFirstResponder(nil)
        default: break
        }
    }
}

@MainActor private final class SegmentedCodeTextView: NSTextView {
    struct PaletteStyle {
        let surface: NSColor
        let selected: NSColor
        let accent: NSColor
        let border: NSColor
        let primary: NSColor
        let disabled: NSColor
        let cornerRadius: CGFloat
        let hairlineWidth: CGFloat
        let spacing: CGFloat
        let verticalPadding: CGFloat
    }

    var codeFormat = OneTimeCodeFormat() { didSet { needsDisplay = true } }
    var codeFont: NSFont = .monospacedDigitSystemFont(ofSize: 13, weight: .regular) {
        didSet {
            font = codeFont
            needsDisplay = true
        }
    }
    var paletteStyle = PaletteStyle(
        surface: .controlBackgroundColor, selected: .selectedContentBackgroundColor.withAlphaComponent(0.2), accent: .controlAccentColor, border: .separatorColor, primary: .labelColor,
        disabled: .disabledControlTextColor, cornerRadius: 6, hairlineWidth: 1, spacing: 4, verticalPadding: 6
    ) { didSet { needsDisplay = true } }
    var isRightToLeft = false { didSet { needsDisplay = true } }
    var isControlEnabled = true {
        didSet {
            isEditable = isControlEnabled
            isSelectable = isControlEnabled
            needsDisplay = true
        }
    }
    var initiallyFocused = false
    private var didApplyInitialFocus = false
    private var dragAnchorIndex: Int?

    var onEditingUpdate: (@MainActor (_ text: String, _ isComposing: Bool) -> Void)?
    var onFocusChange: (@MainActor (Bool) -> Void)?
    var onSubmit: (@MainActor () -> Void)?

    override var acceptsFirstResponder: Bool { isControlEnabled }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        configure()
    }

    required init?(coder _: NSCoder) { nil }

    private func configure() {
        contentType = .oneTimeCode
        isRichText = false
        isFieldEditor = true
        allowsUndo = true
        drawsBackground = false
        focusRingType = .none
        writingToolsBehavior = .none
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        setAccessibilityRole(.textField)
    }

    override func accessibilityRole() -> NSAccessibility.Role? { .textField }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        switch (initiallyFocused && !didApplyInitialFocus && isControlEnabled, unsafe window) {
        case (true, let host?):
            didApplyInitialFocus = true
            _ = host.makeFirstResponder(self)
        default: break
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        needsDisplay = true
        (accepted ? onFocusChange : nil)?(true)
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        needsDisplay = true
        (accepted ? onFocusChange : nil)?(false)
        return accepted
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        needsDisplay = true
        onEditingUpdate?(self.string, hasMarkedText())
    }

    override func unmarkText() {
        super.unmarkText()
        needsDisplay = true
        onEditingUpdate?(self.string, hasMarkedText())
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        super.insertText(string, replacementRange: replacementRange)
        needsDisplay = true
        onEditingUpdate?(self.string, hasMarkedText())
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onEditingUpdate?(self.string, hasMarkedText())
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        needsDisplay = true
    }

    override func doCommand(by selector: Selector) {
        switch (hasMarkedText(), selector) {
        case (true, _): super.doCommand(by: selector)
        case (false, #selector(NSResponder.insertNewline(_:))): onSubmit?()
        case (false, _): super.doCommand(by: selector)
        }
    }

    override func paste(_: Any?) {
        switch (isControlEnabled, NSPasteboard.general.string(forType: .string)) {
        case (true, let pasted?) where !pasted.isEmpty:
            insertText(pasted, replacementRange: selectedRange())
        default: break
        }
    }

    override func mouseDown(with event: NSEvent) {
        switch isControlEnabled {
        case false: break
        case true:
            _ = (unsafe window)?.makeFirstResponder(self)
            switch event.clickCount {
            case 2...:
                dragAnchorIndex = nil
                setSelectedRange(NSRange(location: 0, length: (string as NSString).length))
            default:
                let point = convert(event.locationInWindow, from: nil)
                let index = utf16Offset(at: point)
                dragAnchorIndex = index
                setSelectedRange(NSRange(location: index, length: 0))
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        switch (isControlEnabled, dragAnchorIndex) {
        case (true, let anchor?):
            let point = convert(event.locationInWindow, from: nil)
            let current = utf16Offset(at: point)
            let lower = min(anchor, current)
            let upper = max(anchor, current)
            setSelectedRange(NSRange(location: lower, length: upper - lower))
        default: break
        }
    }

    override func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        unsafe actualRange?.pointee = range
        let characterIndex = characterOffset(forUTF16: range.location, in: string)
        let slotIndex = min(max(0, characterIndex), max(0, codeFormat.length - 1))
        let slot = slotRect(at: slotIndex)
        let windowRect = convert(slot, to: nil)
        return (unsafe window)?.convertToScreen(windowRect) ?? .zero
    }

    override func draw(_ dirtyRect: NSRect) {
        let count = max(1, codeFormat.length)
        let text = string
        let characters = Array(text)
        let selection = selectedRange()
        let marked = hasMarkedText() ? markedRange() : NSRange(location: NSNotFound, length: 0)
        let isFocused = isControlEnabled && (unsafe window)?.firstResponder === self
        let selStart = characterOffset(forUTF16: selection.location, in: text)
        let selEnd = characterOffset(forUTF16: selection.upperBound, in: text)
        let markedStart = marked.location == NSNotFound ? Int.max : characterOffset(forUTF16: marked.location, in: text)
        let markedEnd = marked.location == NSNotFound ? -1 : characterOffset(forUTF16: marked.upperBound, in: text)
        let activeCaretSlot = min(selStart, count - 1)
        let ink = isControlEnabled ? paletteStyle.primary : paletteStyle.disabled
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center

        (0..<count).forEach { offset in
            let rect = slotRect(at: offset)
            switch rect.intersects(dirtyRect) {
            case false: break
            case true:
                let inSelection = isFocused && selection.length > 0 && offset >= selStart && offset < selEnd
                let isActiveSlot = isFocused && selection.length == 0 && offset == activeCaretSlot
                let isMarkedSlot = offset >= markedStart && offset < markedEnd
                let fill = (inSelection || isActiveSlot) ? paletteStyle.selected : paletteStyle.surface
                let border = (inSelection || isActiveSlot) ? paletteStyle.accent : paletteStyle.border
                let inset = paletteStyle.hairlineWidth / 2
                let path = NSBezierPath(roundedRect: rect.insetBy(dx: inset, dy: inset), xRadius: paletteStyle.cornerRadius, yRadius: paletteStyle.cornerRadius)
                fill.setFill()
                path.fill()
                border.setStroke()
                path.lineWidth = paletteStyle.hairlineWidth
                path.stroke()

                switch characters.indices.contains(offset) {
                case true:
                    let glyph = String(characters[offset]) as NSString
                    let attributes: [NSAttributedString.Key: Any] =
                        isMarkedSlot
                        ? [.font: codeFont, .foregroundColor: ink, .paragraphStyle: paragraph, .underlineStyle: NSUnderlineStyle.single.rawValue]
                        : [.font: codeFont, .foregroundColor: ink, .paragraphStyle: paragraph]
                    let size = glyph.size(withAttributes: attributes)
                    let drawRect = NSRect(x: rect.minX, y: rect.minY + (rect.height - size.height) / 2, width: rect.width, height: size.height)
                    glyph.draw(in: drawRect, withAttributes: attributes)
                case false: break
                }

                switch isActiveSlot && !hasMarkedText() {
                case true:
                    let caretHeight = max(12, rect.height - paletteStyle.verticalPadding * 2)
                    let caretX =
                        characters.indices.contains(offset)
                        ? (isRightToLeft ? rect.minX + 5 : rect.maxX - 5)
                        : rect.midX
                    let caretRect = NSRect(x: caretX - 0.75, y: rect.minY + (rect.height - caretHeight) / 2, width: 1.5, height: caretHeight)
                    paletteStyle.accent.setFill()
                    caretRect.fill()
                case false: break
                }
            }
        }
    }

    private func slotRect(at index: Int) -> NSRect {
        let count = max(1, codeFormat.length)
        let spacing = paletteStyle.spacing
        let totalSpacing = spacing * CGFloat(max(0, count - 1))
        let slotWidth = max(1, (bounds.width - totalSpacing) / CGFloat(count))
        let visualIndex = isRightToLeft ? (count - 1 - index) : index
        return NSRect(x: CGFloat(visualIndex) * (slotWidth + spacing), y: bounds.minY, width: slotWidth, height: bounds.height)
    }

    private func utf16Offset(at point: NSPoint) -> Int {
        let count = max(1, codeFormat.length)
        let spacing = paletteStyle.spacing
        let step = max(1, (bounds.width + spacing) / CGFloat(count))
        let rawSlot = min(max(0, Int(floor(point.x / step))), count - 1)
        let logicalSlot = isRightToLeft ? (count - 1 - rawSlot) : rawSlot
        let slot = slotRect(at: logicalSlot)
        let afterSlot = isRightToLeft ? point.x < slot.midX : point.x > slot.midX
        let characters = Array(string)
        let targetCharacter = min(characters.count, logicalSlot + (afterSlot && logicalSlot < characters.count ? 1 : 0))
        return characters.prefix(targetCharacter).reduce(0) { sum, character in sum + character.utf16.count }
    }

    private func characterOffset(forUTF16 utf16Offset: Int, in text: String) -> Int {
        let clamped = min(max(0, utf16Offset), text.utf16.count)
        let index = String.Index(utf16Offset: clamped, in: text)
        return text.distance(from: text.startIndex, to: index)
    }
}

@MainActor private struct SegmentedCodeFieldHost: NSViewRepresentable {
    @Binding var text: String
    let format: OneTimeCodeFormat
    let accessibilityLabel: String
    let font: NSFont
    let style: SegmentedCodeTextView.PaletteStyle
    let isRightToLeft: Bool
    let isEnabled: Bool
    let initiallyFocused: Bool
    @Binding var isFocused: Bool
    var isComposing: Binding<Bool>?
    let onEdit: @MainActor () -> Void
    let onComplete: @MainActor (String) -> Void
    let onSubmit: @MainActor () -> Void

    @MainActor final class Coordinator {
        var parent: SegmentedCodeFieldHost
        var isUpdatingFromSwiftUI = false
        private(set) var composing = false

        init(parent: SegmentedCodeFieldHost) { self.parent = parent }

        func handleEditingUpdate(_ raw: String, composing active: Bool, in textView: SegmentedCodeTextView) {
            switch isUpdatingFromSwiftUI {
            case true: break
            case false:
                switch composing == active {
                case false:
                    composing = active
                    parent.isComposing?.wrappedValue = active
                case true: break
                }
                switch active {
                case true: break
                case false:
                    let previous = parent.format.normalized(parent.text)
                    let normalized = parent.format.normalized(raw)
                    switch normalized == raw {
                    case false:
                        isUpdatingFromSwiftUI = true
                        let currentRange = textView.selectedRange()
                        textView.string = normalized
                        let length = (normalized as NSString).length
                        let location = min(max(0, currentRange.location), length)
                        textView.setSelectedRange(NSRange(location: location, length: 0))
                        isUpdatingFromSwiftUI = false
                    case true: break
                    }
                    switch normalized == parent.text {
                    case false:
                        parent.text = normalized
                        parent.onEdit()
                    case true: break
                    }
                    (normalized.count == parent.format.length && normalized != previous ? parent.onComplete : nil)?(normalized)
                }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> SegmentedCodeTextView {
        let view = SegmentedCodeTextView(frame: .zero, textContainer: nil)
        apply(to: view, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ view: SegmentedCodeTextView, context: Context) {
        context.coordinator.parent = self
        apply(to: view, coordinator: context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: SegmentedCodeTextView, context _: Context) -> CGSize? {
        let lineHeight = ceil(("8" as NSString).size(withAttributes: [.font: font]).height)
        let height = max(1, lineHeight + style.verticalPadding * 2)
        let minWidth = CGFloat(max(1, format.length)) * max(20, lineHeight + 10) + style.spacing * CGFloat(max(0, format.length - 1))
        return CGSize(width: max(1, proposal.width ?? minWidth), height: height)
    }

    static func dismantleNSView(_: SegmentedCodeTextView, coordinator: Coordinator) { coordinator.parent.isComposing?.wrappedValue = false }

    private func apply(to view: SegmentedCodeTextView, coordinator: Coordinator) {
        view.codeFormat = format
        view.codeFont = font
        view.paletteStyle = style
        view.isRightToLeft = isRightToLeft
        view.isControlEnabled = isEnabled
        view.initiallyFocused = initiallyFocused
        view.setAccessibilityLabel(accessibilityLabel)
        view.onEditingUpdate = { [weak coordinator, weak view] raw, composing in
            switch view {
            case let view?: coordinator?.handleEditingUpdate(raw, composing: composing, in: view)
            case nil: break
            }
        }
        view.onFocusChange = { [weak coordinator] focused in
            switch coordinator?.parent.isFocused == focused {
            case false: coordinator?.parent.isFocused = focused
            default: break
            }
        }
        view.onSubmit = { [weak coordinator] in coordinator?.parent.onSubmit() }

        let normalized = format.normalized(text)
        switch (!view.hasMarkedText() && view.string != normalized) {
        case true:
            coordinator.isUpdatingFromSwiftUI = true
            let currentRange = view.selectedRange()
            view.string = normalized
            let length = (normalized as NSString).length
            let start = min(max(0, currentRange.location), length)
            let span = min(max(0, currentRange.length), length - start)
            view.setSelectedRange(NSRange(location: start, length: span))
            coordinator.isUpdatingFromSwiftUI = false
        case false: break
        }

        switch (isFocused, isEnabled, unsafe view.window) {
        case (true, true, let host?) where host.firstResponder !== view:
            _ = host.makeFirstResponder(view)
        case (false, _, let host?) where host.firstResponder === view:
            _ = host.makeFirstResponder(nil)
        default: break
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FieldControl<Leading: View, Trailing: View>: View {
    private let titleResource: LocalizedStringResource
    private let title: Text
    private let mode: FieldMode
    private let validation: FieldValidation?
    private let chrome: FieldChrome?
    private let externalFocus: Binding<Bool>?
    private let initiallyFocused: Bool
    private let leading: Leading
    private let trailing: Trailing

    @Environment(\.theme) private var theme
    @Environment(\.fieldControlMetrics) private var metrics
    @Environment(\.formFieldEvents) private var formFieldEvents
    @Environment(\.fieldReverseSubmit) private var reverseSubmit
    @Environment(\.fieldCompositionBinding) private var externalComposition
    @Environment(\.fieldCommandInterceptor) private var commandInterceptor
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var multilineFocus: Bool
    @State private var nativeFocus = false
    @State private var isComposing = false
    @State private var numericValidation: FieldValidation = .valid
    @State private var focusID = UUID()

    private var usesMultilineSwiftUI: Bool {
        switch mode {
        case .multiline: true
        case .plain(_, _, .vertical): true
        case .plain(_, _, .horizontal), .secure, .search, .numeric, .code: false
        }
    }

    private var isFieldFocused: Bool { usesMultilineSwiftUI ? multilineFocus : nativeFocus }

    private var bodyFont: NSFont { theme.typography.body.resolve(in: fontContext).ctFont as NSFont }
    private var primaryInk: NSColor { NSColor(cgColor: theme.colors.resolved(for: colorScheme, contrast: contrast)[.primary].cgColor) ?? .labelColor }
    private var disabledInk: NSColor { NSColor(cgColor: theme.colors.resolved(for: colorScheme, contrast: contrast)[.disabled].cgColor) ?? .disabledControlTextColor }

    public init(
        _ title: LocalizedStringResource, mode: FieldMode, validation: FieldValidation? = nil, chrome: FieldChrome? = nil, focus: Binding<Bool>? = nil, initiallyFocused: Bool = false,
        @ContentBuilder leading: () -> Leading = { EmptyView() }, @ContentBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        titleResource = title
        self.title = Text(title)
        self.mode = mode
        self.validation = validation
        self.chrome = chrome
        externalFocus = focus
        self.initiallyFocused = initiallyFocused
        self.leading = leading()
        self.trailing = trailing()
    }

    public var body: some View {
        let label = titleResource.resolved(in: locale)
        let composition = Binding(
            get: { isComposing },
            set: { active in
                isComposing = active
                externalComposition?.wrappedValue = active
            })
        return HStack(spacing: metrics.contentSpacing ?? theme.spacing.xs) {
            leading
            switch mode {
            case .plain(let text, let prompt, .horizontal):
                let tracked = text.trackingEdits(formFieldEvents)
                NativeSingleLineField(
                    text: tracked, accessibilityLabel: label, font: bodyFont, textColor: isEnabled ? primaryInk : disabledInk, isEnabled: isEnabled, initiallyFocused: initiallyFocused,
                    isFocused: $nativeFocus, isComposing: composition,
                    commands: NativeFieldCommands(
                        onSubmit: { isShifted in
                            switch commandInterceptor?.onSubmit?(isShifted) {
                            case true?: return true
                            default:
                                formFieldEvents?.record(.submit)
                                return true
                            }
                        },
                        onCancel: commandInterceptor?.onCancel,
                        onMoveUp: commandInterceptor?.onMoveUp,
                        onMoveDown: commandInterceptor?.onMoveDown,
                        onDeleteWhenEmpty: commandInterceptor?.onDeleteWhenEmpty)
                ).overlay(alignment: .leading) {
                    (tracked.wrappedValue.isEmpty && !isComposing ? prompt : nil).map { prompt in
                        prompt.font(theme.typography.body).foregroundStyle(theme.colors.secondary).allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
            case .plain(let text, let prompt, .vertical):
                TextField(text: text.trackingEdits(formFieldEvents), prompt: prompt, axis: .vertical) { title }.textFieldStyle(.plain).focusEffectDisabled().focused($multilineFocus)
            case .multiline(let text, let prompt, let lineLimit):
                TextField(text: text.trackingEdits(formFieldEvents), prompt: prompt, axis: .vertical) { title }.lineLimit(lineLimit).textFieldStyle(.plain).focusEffectDisabled().focused(
                    $multilineFocus)
            case .secure(let text, let prompt, let reveal, let copyTTL):
                SecureEntry(
                    title: label, text: text.trackingEdits(formFieldEvents), prompt: prompt, reveal: reveal, copyTTL: copyTTL, initiallyFocused: initiallyFocused, isFocused: $nativeFocus,
                    isComposing: composition, font: bodyFont, textColor: isEnabled ? primaryInk : disabledInk
                ) { formFieldEvents?.record(.submit) }
            case .search(let text, let prompt, let showsClearButton, let onSubmit):
                SearchEntry(
                    title: label, text: text.trackingEdits(formFieldEvents), prompt: prompt, showsClearButton: showsClearButton, initiallyFocused: initiallyFocused, isFocused: $nativeFocus,
                    isComposing: composition, font: bodyFont, textColor: isEnabled ? primaryInk : disabledInk, onSubmit: onSubmit, onReverseSubmit: reverseSubmit)
            case .numeric(let value, let scale, let format, let unit, let scrubbing, let onEditingChanged):
                let draftValidation = Binding(
                    get: { numericValidation },
                    set: { validation in
                        numericValidation = validation
                        formFieldEvents?.validateDraft(focusID, validation)
                    })
                NumericEntry(
                    title: title, accessibilityTitle: label, value: value, validation: draftValidation, scale: scale, format: format, unit: unit, scrubbing: scrubbing,
                    initiallyFocused: initiallyFocused, isFocused: $nativeFocus, isComposing: composition, font: bodyFont, textColor: isEnabled ? primaryInk : disabledInk,
                    onEditingChanged: onEditingChanged)
            case .code(let text, let format, let presentation, let onComplete):
                CodeEntry(
                    accessibilityTitle: label, text: text, format: format, presentation: presentation, initiallyFocused: initiallyFocused, isFocused: $nativeFocus, isComposing: composition,
                    onComplete: onComplete
                ) { formFieldEvents?.record(.submit) }
            }
            trailing
        }.onChange(of: isFieldFocused) { previous, current in
            (previous && !current ? formFieldEvents : nil)?.record(.blur)
            (externalFocus?.wrappedValue != current ? externalFocus : nil)?.wrappedValue = current
        }.onChange(of: externalFocus?.wrappedValue, initial: true) { _, requested in
            switch (requested, isFieldFocused, isEnabled) {
            case (true?, false, true): setFocus(true)
            case (false?, true, _): setFocus(false)
            default: ()
            }
        }.onChange(of: formFieldEvents, initial: true) { previous, current in
            (previous == current ? nil : previous)?.detachFocus(focusID)
            current?.attachFocus(focusID) { setFocus(true) }
        }.onDisappear {
            formFieldEvents?.detachFocus(focusID)
            externalFocus?.wrappedValue = false
            externalComposition?.wrappedValue = false
        }.defaultFocus($multilineFocus, usesMultilineSwiftUI && initiallyFocused && isEnabled).onSubmit {
            switch usesMultilineSwiftUI {
            case true: formFieldEvents?.record(.submit)
            case false: ()
            }
        }.modifier(FieldChromeModifier(validation: numericValidation == .valid ? validation : (validation ?? .valid).merging(with: numericValidation), chrome: chrome, isFocused: isFieldFocused))
    }

    private func setFocus(_ focused: Bool) {
        switch usesMultilineSwiftUI {
        case true: multilineFocus = focused
        case false: nativeFocus = focused
        }
    }
}

private struct SearchEntry: View {
    let title: String
    @Binding var text: String
    let prompt: Text?
    let showsClearButton: Bool
    let initiallyFocused: Bool
    @Binding var isFocused: Bool
    let isComposing: Binding<Bool>
    let font: NSFont
    let textColor: NSColor
    let onSubmit: @MainActor () -> Void
    let onReverseSubmit: (@MainActor () -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.fieldControlMetrics) private var metrics
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.formFieldEvents) private var formFieldEvents
    @Environment(\.fieldCommandInterceptor) private var commandInterceptor

    var body: some View {
        HStack(spacing: metrics.contentSpacing ?? theme.spacing.xs) {
            Image(systemName: "magnifyingglass").font(theme.typography.callout).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
            NativeSingleLineField(
                text: $text, accessibilityLabel: title, accessibilitySubrole: .searchField, font: font, textColor: textColor, isEnabled: isEnabled, initiallyFocused: initiallyFocused,
                isFocused: $isFocused, isComposing: isComposing,
                commands: NativeFieldCommands(
                    onSubmit: { isShifted in
                        switch (isEnabled && (formFieldEvents?.submit() ?? true), isShifted, onReverseSubmit) {
                        case (true, true, let reverse?):
                            reverse()
                            return true
                        case (true, _, _):
                            onSubmit()
                            return true
                        case (false, _, _): return false
                        }
                    },
                    onCancel: {
                        switch (isEnabled, text.isEmpty) {
                        case (true, false):
                            text = ""
                            return true
                        default: return commandInterceptor?.onCancel?() ?? false
                        }
                    },
                    onMoveUp: commandInterceptor?.onMoveUp,
                    onMoveDown: commandInterceptor?.onMoveDown,
                    onDeleteWhenEmpty: commandInterceptor?.onDeleteWhenEmpty)
            ).overlay(alignment: .leading) {
                (text.isEmpty && !isComposing.wrappedValue ? (prompt ?? Text(.search)) : nil).map { placeholder in
                    placeholder.font(theme.typography.body).foregroundStyle(theme.colors.secondary).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            (showsClearButton && !text.isEmpty ? LocalizedStringResource("Clear search", bundle: .module) : nil).map { label in
                FieldClearButton(label: label) {
                    text = ""
                    isFocused = true
                }
            }
        }.motionAnimation(.micro, value: text.isEmpty)
    }
}

private struct SecureEntry: View {
    let title: String
    @Binding var text: String
    let prompt: Text?
    let reveal: SecretReveal
    let copyTTL: Duration?
    let initiallyFocused: Bool
    @Binding var isFocused: Bool
    let isComposing: Binding<Bool>
    let font: NSFont
    let textColor: NSColor
    let onSubmit: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @State private var isRevealed = false
    @FocusState private var isRevealFocused: Bool

    var body: some View {
        Group {
            SecureRevealFieldHost(
                text: $text, isRevealed: $isRevealed, isFocused: $isFocused, isComposing: isComposing, accessibilityLabel: title, font: font, textColor: textColor, isEnabled: isEnabled,
                initiallyFocused: initiallyFocused, onSubmit: onSubmit
            ).overlay(alignment: .leading) {
                (text.isEmpty && !isComposing.wrappedValue ? prompt : nil).map { placeholder in
                    placeholder.font(theme.typography.body).foregroundStyle(theme.colors.secondary).allowsHitTesting(false).accessibilityHidden(true)
                }
            }

            (text.isEmpty ? nil : copyTTL).map { ttl in CopyFeedbackButton(Text("Copy secret", bundle: .module)) { NSPasteboard.general.writeSecret(text, expiringAfter: ttl) != nil } }

            switch reveal {
            case .never: EmptyView()
            case .untilResigned, .untilMasked:
                Button {
                    switch isComposing.wrappedValue {
                    case true: ()
                    case false: isRevealed.toggle()
                    }
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye").font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
                }.buttonStyle(.plain).focused($isRevealFocused).focusEffectDisabled().focusVisibleRing(isFocused: isRevealFocused, tier: .pill).accessibilityLabel(
                    Text(isRevealed ? "Hide value" : "Show value", bundle: .module))
            }
        }.onChange(of: reveal) {
            switch (reveal, isRevealed) {
            case (.never, true): isRevealed = false
            case (.never, false), (.untilResigned, _), (.untilMasked, _): ()
            }
        }.onChange(of: isFocused || isRevealFocused) { _, ownsFocus in (ownsFocus ? nil : remaskIfResigned)?() }.onChange(of: isEnabled) { _, enabled in (enabled ? nil : remaskIfResigned)?() }
            .observeWindow(onEvent: { event, _ in
                switch event {
                case .resignedKey, .willResignActive, .willMiniaturize, .willClose: remaskIfResigned()
                default: ()
                }
            })
    }

    private func remaskIfResigned() {
        switch (reveal, isRevealed) {
        case (.untilResigned, true):
            isRevealed = false
            isFocused = false
        case (.untilResigned, false), (.never, _), (.untilMasked, _): ()
        }
    }
}

private struct NumericEntry: View {
    // --- [STATE]

    let title: Text
    let accessibilityTitle: String
    @Binding var value: Double
    @Binding var validation: FieldValidation
    let scale: NumericScale
    let format: FloatingPointFormatStyle<Double>
    let unit: Text?
    let scrubbing: Axis?
    let initiallyFocused: Bool
    @Binding var isFocused: Bool
    let isComposing: Binding<Bool>
    let font: NSFont
    let textColor: NSColor
    let onEditingChanged: (@MainActor (Bool) -> Void)?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.formFieldEvents) private var events
    @State private var draft: (text: String, expected: UInt64)?
    @State private var isEditing = false
    @FocusState private var isScrubFocused: Bool

    private var displayedValue: String { scale.formatted(value, as: format) }

    // --- [BODY]

    var body: some View {
        let text = Binding(
            get: { draft?.text ?? displayedValue },
            set: { typed in
                switch typed == draft?.text ? nil : typed {
                case let next?:
                    draft = (next, draft?.expected ?? value.bitPattern)
                    validation = .valid
                    editingChanged(true)
                    events?.record(.change)
                case nil: ()
                }
            })
        let templates = (scale.hasBoundedDomain ? scale.boundedRange : nil).map { limits in [limits.lowerBound, limits.upperBound].map { scale.formatted($0, as: format) } } ?? []
        ZStack(alignment: .trailing) {
            ForEach(Array(Set(templates + [displayedValue])).sorted(), id: \.self) { template in Text(verbatim: template).fixedSize().hidden().accessibilityHidden(true) }
            NativeSingleLineField(
                text: text, accessibilityLabel: accessibilityTitle, font: NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular), textColor: textColor, alignment: .right,
                disableAutocorrection: true, disableWritingTools: true, isEnabled: isEnabled, initiallyFocused: initiallyFocused, isFocused: $isFocused, isComposing: isComposing,
                commands: NativeFieldCommands(
                    onSubmit: { _ in
                        switch isEnabled {
                        case true:
                            _ = commit()
                            events?.record(.submit)
                            return true
                        case false: return false
                        }
                    },
                    onCancel: {
                        switch draft {
                        case .some:
                            finishDraft()
                            return true
                        case nil: return false
                        }
                    },
                    onMoveUp: { modifiers in
                        let eventModifiers = EventModifiers(appKitFlags: modifiers)
                        let delta = ValueScrubbingMath.keyboardDelta(key: .upArrow, modifiers: eventModifiers, axes: .vertical, layoutDirection: .leftToRight)
                        return isEnabled && delta.map { step(by: $0.y) } == true
                    },
                    onMoveDown: { modifiers in
                        let eventModifiers = EventModifiers(appKitFlags: modifiers)
                        let delta = ValueScrubbingMath.keyboardDelta(key: .downArrow, modifiers: eventModifiers, axes: .vertical, layoutDirection: .leftToRight)
                        return isEnabled && delta.map { step(by: $0.y) } == true
                    },
                    onAdjustableStep: { direction in _ = step(by: Double(direction)) })
            ).onChange(of: isFocused) { previous, current in
                switch (previous, current, draft) {
                case (true, false, .some):
                    _ = commit()
                    editingChanged(false)
                case (false, true, .some): editingChanged(true)
                default: ()
                }
            }.onChange(of: value.bitPattern) { _, bits in (draft.map { $0.expected != bits } == true ? finishDraft : nil)?() }.onChange(of: isEnabled) { _, enabled in
                (enabled ? nil : finishDraft)?()
            }.onChange(of: scale) { _, _ in finishDraft() }.onDisappear(perform: finishDraft)
        }.monospacedDigit().fixedSize(horizontal: scale.hasBoundedDomain, vertical: false)

        switch scrubbing {
        case nil: unit?.font(theme.typography.caption).foregroundStyle(theme.colors.secondary).accessibilityHidden(true)
        case let axis?:
            Group { unit ?? Text(Image(systemName: axis == .horizontal ? "arrow.left.and.right" : "arrow.up.and.down")) }.font(theme.typography.caption).foregroundStyle(
                isEnabled ? theme.colors.secondary : theme.colors.disabled
            ).focusable(isEnabled).focused($isScrubFocused).focusEffectDisabled().focusVisibleRing(isFocused: isScrubFocused).accessibilityElement(children: .ignore).accessibilityLabel(title)
                .accessibilityValue(Text(verbatim: displayedValue)).valueScrubbing(
                    $value.trackingEdits(events), scale: scale, axis: axis,
                    onEditingChanged: { editing in
                        (editing ? finishDraft : nil)?()
                        onEditingChanged?(editing)
                    })
        }
    }

    // --- [EDITS]

    private func step(by offset: Double) -> Bool {
        let old = value
        let updated = commit(applying: { scale.advance($0, steps: 1, scaleMultiplier: offset) })
        return updated || value != old
    }

    private func commit(applying adjustment: ((Double) -> Double)? = nil) -> Bool {
        let base = draft.flatMap { edit in edit.expected == value.bitPattern ? format.number(in: edit.text) : nil }.flatMap { $0.isFinite ? $0 : nil }
        switch (isEnabled, draft, base, adjustment) {
        case (false, _, _, _): return false
        case (true, nil, _, nil): return true
        case (true, let edit?, nil, _) where edit.expected == value.bitPattern:
            validation = .invalid(Text("Enter a number.", bundle: .module))
            return false
        default:
            let committed = base.map { scale.snap($0) } ?? value
            let next = adjustment?(committed) ?? committed
            switch next.bitPattern == value.bitPattern ? nil : next {
            case let updated?:
                editingChanged(true)
                $value.trackingEdits(events).wrappedValue = updated
            case nil: ()
            }
            finishDraft()
            return true
        }
    }

    private func finishDraft() {
        draft = nil
        validation = .valid
        editingChanged(false)
    }

    private func editingChanged(_ began: Bool) {
        let changed = isEditing != began
        isEditing = began
        (changed ? onEditingChanged : nil)?(began)
    }
}

private struct CodeEntry: View {
    let accessibilityTitle: String
    @Binding var text: String
    let format: OneTimeCodeFormat
    let presentation: OneTimeCodePresentation
    let initiallyFocused: Bool
    @Binding var isFocused: Bool
    let isComposing: Binding<Bool>
    let onComplete: @MainActor (String) -> Void
    let onSubmit: @MainActor () -> Void

    @Environment(\.theme) private var theme
    @Environment(\.fieldControlMetrics) private var metrics
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.formFieldEvents) private var formFieldEvents
    @State private var composition: String?

    private var codeFont: NSFont {
        let resolved = theme.typography.code.resolve(in: fontContext).ctFont as NSFont
        return NSFont.monospacedDigitSystemFont(ofSize: resolved.pointSize, weight: .regular)
    }

    var body: some View {
        let resolvedPalette = theme.colors.resolved(for: colorScheme, contrast: contrast)
        let editing = $text.trackingEdits(formFieldEvents)
        return Group {
            switch presentation {
            case .inline:
                let sanitized = Binding(
                    get: { composition ?? text },
                    set: { typed, transaction in
                        switch (isEnabled, isComposing.wrappedValue) {
                        case (true, true): composition = typed
                        case (true, false):
                            composition = nil
                            let previous = format.normalized(text)
                            let code = format.normalized(typed)
                            editing.transaction(transaction).wrappedValue = code
                            (code.count == format.length && code != previous && code == text ? onComplete : nil)?(code)
                        case (false, _): ()
                        }
                    })
                NativeSingleLineField(
                    text: sanitized, accessibilityLabel: accessibilityTitle, font: codeFont,
                    textColor: NSColor(cgColor: resolvedPalette[isEnabled ? .primary : .disabled].cgColor) ?? .labelColor, contentType: .oneTimeCode, disableAutocorrection: true,
                    disableWritingTools: true, isEnabled: isEnabled, initiallyFocused: initiallyFocused, isFocused: $isFocused, isComposing: isComposing,
                    commands: NativeFieldCommands(onSubmit: { _ in
                        onSubmit()
                        return true
                    }))
            case .segmented:
                let style = SegmentedCodeTextView.PaletteStyle(
                    surface: NSColor(cgColor: resolvedPalette[.surface].cgColor) ?? .controlBackgroundColor,
                    selected: NSColor(cgColor: resolvedPalette[.selected].cgColor) ?? .selectedContentBackgroundColor,
                    accent: NSColor(cgColor: resolvedPalette[.accent].cgColor) ?? .controlAccentColor,
                    border: NSColor(cgColor: resolvedPalette[.borderSubtle].cgColor) ?? .separatorColor,
                    primary: NSColor(cgColor: resolvedPalette[.primary].cgColor) ?? .labelColor,
                    disabled: NSColor(cgColor: resolvedPalette[.disabled].cgColor) ?? .disabledControlTextColor,
                    cornerRadius: theme.radii.control,
                    hairlineWidth: 1.0 / max(1, displayScale),
                    spacing: metrics.segmentedCellSpacing ?? theme.spacing.xxs,
                    verticalPadding: metrics.segmentedCellVerticalPadding ?? theme.spacing.xs)
                SegmentedCodeFieldHost(
                    text: $text, format: format, accessibilityLabel: accessibilityTitle, font: codeFont, style: style, isRightToLeft: layoutDirection == .rightToLeft, isEnabled: isEnabled,
                    initiallyFocused: initiallyFocused, isFocused: $isFocused, isComposing: isComposing, onEdit: { formFieldEvents?.record(.change) }, onComplete: onComplete, onSubmit: onSubmit)
            }
        }.onChange(of: format.normalized(text), initial: true) { _, normalized in
            switch normalized == text ? nil : normalized {
            case let updated?: text = updated
            case nil: ()
            }
        }.onChange(of: isFocused) { _, focused in composition = focused ? composition : nil }
    }
}
