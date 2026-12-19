internal import AppKit
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SecretReveal: Hashable, Sendable {
    case never
    case untilResigned
    case untilMasked
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

// --- [NATIVE_FIELDS] -------------------------------------------------------------------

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

    override var undoManager: UndoManager? { sharedUndoManager }

    var activeField: NSTextField { isRevealed ? plainField : maskedField }

    var activeEditor: NSTextView? { activeField.currentEditor() as? NSTextView }

    var hasMarkedText: Bool { activeEditor?.hasMarkedText() == true }

    var ownsFirstResponder: Bool { FocusRestoreStack.unwrapResponder((unsafe window)?.firstResponder) === activeField }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        [maskedField, plainField].forEach { field in
            field.configureSingleLine()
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
        case (true, let host?): didApplyInitialFocus = FocusTrap.focus(activeField, in: host)
        default: break
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch (ownsFirstResponder && !hasMarkedText, modifiers, event.charactersIgnoringModifiers?.lowercased()) {
        case (true, [.command], "z") where sharedUndoManager.canUndo:
            sharedUndoManager.undo()
            return true
        case (true, [.command, .shift], "z") where sharedUndoManager.canRedo:
            sharedUndoManager.redo()
            return true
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
        private var committed: (text: String, selection: NSRange)
        private var isApplyingProgrammatic = false

        init(parent: SecureRevealFieldHost) {
            self.parent = parent
            committed = (parent.text, NSRange(location: parent.text.utf16.count, length: 0))
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            switch (notification.object as? NSTextField, container) {
            case (let field?, let container?) where field === container.activeField:
                container.activeEditor?.configureEditing(nativeUndo: false)
                (isApplyingProgrammatic ? nil : parent.$isFocused)?.commit(true)
            default: ()
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            switch (isApplyingProgrammatic, notification.object as? NSTextField, container) {
            case (false, let field?, let container?) where field === container.activeField:
                let composing = container.hasMarkedText
                parent.isComposing?.commit(composing)
                (composing ? nil : field).map { commit($0, in: container) }
            default: break
            }
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            switch (isApplyingProgrammatic, notification.object as? NSTextField, container) {
            case (false, let field?, let container?) where field === container.activeField:
                parent.isComposing?.commit(false)
                commit(field, in: container)
                parent.$isFocused.commit(false)
            default: ()
            }
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch textView.hasMarkedText() {
            case true: return false
            case false:
                parent.isComposing?.commit(false)
                switch selector {
                case #selector(NSResponder.insertNewline(_:)):
                    parent.onSubmit()
                    return true
                default: return false
                }
            }
        }

        private func commit(_ field: NSTextField, in container: SecureRevealContainerView) {
            let previous = committed
            let proposed = field.stringValue
            let selection = container.activeEditor?.selectedRange() ?? previous.selection
            parent.$text.commit(proposed)
            let accepted = parent.text
            apply((accepted, selection), in: container)
            (accepted == previous.text ? nil : container.sharedUndoManager).map { registerUndo(restoring: previous, in: $0) }
        }

        private func registerUndo(restoring previous: (text: String, selection: NSRange), in manager: UndoManager) {
            let group = manager.groupingLevel == 0 ? manager : nil
            group?.beginUndoGrouping()
            manager.registerUndo(withTarget: self) { target in
                target.container.map { view in
                    let current = target.committed
                    target.parent.$text.commit(previous.text)
                    let accepted = target.parent.text
                    target.apply((accepted, accepted == previous.text ? previous.selection : current.selection), in: view)
                    (accepted == current.text ? nil : view.sharedUndoManager).map { target.registerUndo(restoring: current, in: $0) }
                }
            }
            group?.endUndoGrouping()
        }

        private func apply(_ value: (text: String, selection: NSRange), in container: SecureRevealContainerView) {
            isApplyingProgrammatic = true
            defer { isApplyingProgrammatic = false }
            committed = (value.text, value.selection.clamped(to: value.text))
            let field = container.activeField
            (field.stringValue == committed.text ? nil : field)?.stringValue = committed.text
            container.activeEditor.flatMap { editor in editor.selectedRange() == committed.selection ? nil : editor }?.setSelectedRange(committed.selection)
        }

        func synchronize(_ value: String, in container: SecureRevealContainerView) {
            switch (container.hasMarkedText, value == container.activeField.stringValue) {
            case (false, false):
                container.sharedUndoManager.removeAllActions(withTarget: self)
                apply((value, container.activeEditor?.selectedRange() ?? committed.selection), in: container)
            default: ()
            }
        }

        func transitionReveal(to revealed: Bool, in container: SecureRevealContainerView) {
            switch (revealed == container.isRevealed, revealed && container.hasMarkedText) {
            case (true, _), (_, true): ()
            case (false, false):
                isApplyingProgrammatic = true
                defer { isApplyingProgrammatic = false }
                let wasFocused = container.ownsFirstResponder
                let current: (text: String, selection: NSRange) =
                    container.hasMarkedText ? committed : (container.activeField.stringValue, container.activeEditor?.selectedRange() ?? committed.selection)
                _ = (container.hasMarkedText ? container.activeField : nil)?.abortEditing()
                container.isRevealed = revealed
                let target = container.activeField
                target.stringValue = current.text
                committed.selection = current.selection.clamped(to: current.text)
                switch (wasFocused, unsafe container.window) {
                case (true, let host?) where FocusTrap.focus(target, in: host): container.activeEditor?.setSelectedRange(committed.selection)
                default: break
                }
                let inactive = revealed ? container.maskedField : container.plainField
                inactive.stringValue = ""
                (wasFocused ? parent.$isFocused : nil)?.commit(container.ownsFirstResponder)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> SecureRevealContainerView {
        let container = SecureRevealContainerView(frame: .zero)
        context.coordinator.container = container
        container.maskedField.delegate = context.coordinator
        container.plainField.delegate = context.coordinator
        container.isRevealed = isRevealed
        apply(to: container, coordinator: context.coordinator)
        return container
    }

    func updateNSView(_ container: SecureRevealContainerView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.transitionReveal(to: isRevealed, in: container)
        apply(to: container, coordinator: context.coordinator)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView container: SecureRevealContainerView, context _: Context) -> CGSize? { container.activeField.fittedSize(proposal, minimumWidth: 44) }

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
            (field.cell as? NSTextFieldCell)?.setWantsNotificationForMarkedText(isComposing != nil)
            field.setAccessibilityLabel(accessibilityLabel)
        }

        coordinator.synchronize(text, in: container)

        switch (isFocused && isEnabled, unsafe container.window) {
        case (true, let host?) where !container.ownsFirstResponder: FocusTrap.focus(container.activeField, in: host)
        case (false, let host?) where container.ownsFirstResponder: _ = host.makeFirstResponder(nil)
        default: break
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct SecureEntry: View {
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
                    isRevealed.toggle()
                } label: {
                    Image(systemName: isRevealed ? "eye.slash" : "eye").font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
                }.disabled(isComposing.wrappedValue).buttonStyle(.plain).focused($isRevealFocused).focusEffectDisabled().focusVisibleRing(isFocused: isRevealFocused, tier: .pill).accessibilityLabel(
                    Text(isRevealed ? "Hide value" : "Show value", bundle: .module))
            }
        }.onChange(of: reveal) {
            switch (reveal, isRevealed) {
            case (.never, true): isRevealed = false
            case (.never, false), (.untilResigned, _), (.untilMasked, _): ()
            }
        }.onChange(of: isRevealed) { _, revealed in (revealed ? nil : isComposing)?.commit(false) }.onChange(of: isFocused || isRevealFocused) { _, ownsFocus in (ownsFocus ? nil : remaskIfResigned)?()
        }.onChange(of: isEnabled) { _, enabled in (enabled ? nil : remaskIfResigned)?() }.observeWindow(onEvent: { event, _ in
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
