internal import AppKit
internal import Color
public import Foundation
internal import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public enum OneTimeCodePresentation: Hashable, Sendable {
    case inline
    case segmented
}

public struct OneTimeCodeFormat: Hashable, Sendable {
    public let length: Int
    public let allowed: CharacterSet

    public init(length: Int = 6, allowed: CharacterSet = CharacterSet(charactersIn: "0"..."9")) {
        self.length = max(1, length)
        self.allowed = allowed
    }

    public func normalized(_ candidate: String) -> String { String(candidate.lazy.filter { character in character.unicodeScalars.allSatisfy(allowed.contains) }.prefix(length)) }
}

// --- [NATIVE_FIELDS] -------------------------------------------------------------------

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
        disabled: .disabledControlTextColor, cornerRadius: 6, hairlineWidth: 1, spacing: 4, verticalPadding: 6)
    { didSet { needsDisplay = true } }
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
    private var isHandlingInput = false
    private var dragAnchorIndex: Int?

    var onEditingUpdate: (@MainActor (SegmentedCodeTextView) -> Void)?
    var onFocusChange: (@MainActor (Bool) -> Void)?
    var onSubmit: (@MainActor () -> Void)?

    override var acceptsFirstResponder: Bool { isControlEnabled }

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        contentType = .oneTimeCode
        isRichText = false
        isFieldEditor = true
        drawsBackground = false
        focusRingType = .none
        configureEditing()
        textContainerInset = .zero
        unsafe textContainer?.lineFragmentPadding = 0
    }
    required init?(coder _: NSCoder) { nil }

    override func accessibilityRole() -> NSAccessibility.Role? { .textField }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        switch (initiallyFocused && !didApplyInitialFocus && isControlEnabled, unsafe window) {
        case (true, let host?): didApplyInitialFocus = FocusTrap.focus(self, in: host)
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
        handleInput { super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange) }
    }

    override func unmarkText() { handleInput { super.unmarkText() } }

    override func insertText(_ string: Any, replacementRange: NSRange) { handleInput { super.insertText(string, replacementRange: replacementRange) } }

    override func didChangeText() {
        super.didChangeText()
        publishInput()
    }

    private func handleInput(_ operation: () -> Void) {
        let nested = isHandlingInput
        isHandlingInput = true
        operation()
        isHandlingInput = nested
        publishInput()
    }

    private func publishInput() {
        needsDisplay = true
        (isHandlingInput ? nil : onEditingUpdate)?(self)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        needsDisplay = true
    }

    override func insertNewline(_ sender: Any?) { hasMarkedText() ? super.insertNewline(sender) : onSubmit?() }

    override func paste(_: Any?) {
        switch (isControlEnabled, NSPasteboard.general.string(forType: .string)) {
        case (true, let pasted?) where !pasted.isEmpty: insertText(pasted, replacementRange: selectedRange())
        default: break
        }
    }

    override func mouseDown(with event: NSEvent) {
        (isControlEnabled ? event : nil).map { event in
            _ = (unsafe window)?.makeFirstResponder(self)
            dragAnchorIndex = event.clickCount >= 2 ? nil : utf16Offset(at: convert(event.locationInWindow, from: nil))
            setSelectedRange(dragAnchorIndex.map { NSRange(location: $0, length: 0) } ?? NSRange(location: 0, length: string.utf16.count))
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
        let text = string
        let bounded = range.clamped(to: text)
        let characterIndex = characterOffset(forUTF16: bounded.location, in: text)
        let slotIndex = min(max(0, characterIndex), max(0, codeFormat.length - 1))
        let representedLength = bounded.length == 0 ? 0 : text.dropFirst(characterIndex).prefix(1).utf16.count
        unsafe actualRange?.pointee = NSRange(location: bounded.location, length: representedLength)
        let slot = slotRect(at: slotIndex)
        let windowRect = convert(slot, to: nil)
        return (unsafe window)?.convertToScreen(windowRect) ?? .zero
    }

    override func draw(_ dirtyRect: NSRect) {
        let count = codeFormat.length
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

        (0..<count).lazy.map { ($0, self.slotRect(at: $0)) }.filter { $0.1.intersects(dirtyRect) }.forEach { offset, rect in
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

            let character = characters.indices.contains(offset) ? characters[offset] : nil
            character.map { character in
                let glyph = String(character) as NSString
                let attributes: [NSAttributedString.Key: Any] =
                    isMarkedSlot
                    ? [.font: codeFont, .foregroundColor: ink, .paragraphStyle: paragraph, .underlineStyle: NSUnderlineStyle.single.rawValue]
                    : [.font: codeFont, .foregroundColor: ink, .paragraphStyle: paragraph]
                let size = glyph.size(withAttributes: attributes)
                let drawRect = NSRect(x: rect.minX, y: rect.minY + (rect.height - size.height) / 2, width: rect.width, height: size.height)
                glyph.draw(in: drawRect, withAttributes: attributes)
            }
            let caret = isActiveSlot && marked.location == NSNotFound ? (character == nil ? rect.midX : isRightToLeft ? rect.minX + 5 : rect.maxX - 5) : nil
            caret.map { caretX in
                let caretHeight = max(12, rect.height - paletteStyle.verticalPadding * 2)
                let caretRect = NSRect(x: caretX - 0.75, y: rect.minY + (rect.height - caretHeight) / 2, width: 1.5, height: caretHeight)
                paletteStyle.accent.setFill()
                caretRect.fill()
            }
        }
    }

    private var slotGeometry: (width: CGFloat, advance: CGFloat) {
        let count = CGFloat(codeFormat.length)
        let spacing = min(max(0, paletteStyle.spacing), max(0, bounds.width / count - 1))
        let width = max(0, (bounds.width - spacing * (count - 1)) / count)
        return (width, width + spacing)
    }

    private func slotRect(at index: Int) -> NSRect {
        let geometry = slotGeometry
        let visualIndex = isRightToLeft ? codeFormat.length - 1 - index : index
        return NSRect(x: bounds.minX + CGFloat(visualIndex) * geometry.advance, y: bounds.minY, width: geometry.width, height: bounds.height)
    }

    private func utf16Offset(at point: NSPoint) -> Int {
        let count = codeFormat.length
        let advance = slotGeometry.advance
        let offset = advance > 0 ? ((point.x - bounds.minX) / advance).rounded(.down) : 0
        let rawSlot = Int(exactly: min(max(0, offset), CGFloat(count - 1))) ?? count - 1
        let logicalSlot = isRightToLeft ? (count - 1 - rawSlot) : rawSlot
        let slot = slotRect(at: logicalSlot)
        let afterSlot = isRightToLeft ? point.x < slot.midX : point.x > slot.midX
        return string.prefix(logicalSlot + (afterSlot ? 1 : 0)).utf16.count
    }

    private func characterOffset(forUTF16 utf16Offset: Int, in text: String) -> Int {
        let range = NSRange(location: utf16Offset, length: 0).clamped(to: text)
        let index = String.Index(utf16Offset: range.location, in: text)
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
    let onSubmit: @MainActor () -> Void

    @MainActor final class Coordinator {
        var parent: SegmentedCodeFieldHost
        var isUpdatingFromSwiftUI = false

        init(parent: SegmentedCodeFieldHost) { self.parent = parent }

        func synchronize(_ value: String, in view: SegmentedCodeTextView) {
            let replacement = !view.hasMarkedText() && view.string != value ? value : nil
            replacement.map { text in
                isUpdatingFromSwiftUI = true
                defer { isUpdatingFromSwiftUI = false }
                let source = view.string as NSString
                let selection = view.selectedRange().clamped(to: view.string)
                let format = parent.format
                func normalizedOffset(_ offset: Int) -> Int {
                    let boundary = offset < source.length ? source.rangeOfComposedCharacterSequence(at: offset).location : source.length
                    return format.normalized(source.substring(to: boundary)).utf16.count
                }
                let projected = NSRange(normalizedOffset(selection.location)..<normalizedOffset(selection.upperBound))
                view.string = text
                view.setSelectedRange(projected.clamped(to: text))
            }
        }

        func handleEditingUpdate(_ view: SegmentedCodeTextView) {
            switch (isUpdatingFromSwiftUI, view.hasMarkedText()) {
            case (true, _): ()
            case (false, true): parent.isComposing?.commit(true)
            case (false, false):
                parent.isComposing?.commit(false)
                parent.$text.commit(view.string)
                synchronize(parent.text, in: view)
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
        view.onEditingUpdate = { [weak coordinator] view in coordinator?.handleEditingUpdate(view) }
        view.onFocusChange = { [weak coordinator] focused in coordinator?.parent.$isFocused.commit(focused) }
        view.onSubmit = { [weak coordinator] in coordinator?.parent.onSubmit() }

        coordinator.synchronize(text, in: view)

        switch (isFocused && isEnabled, unsafe view.window) {
        case (true, let host?) where host.firstResponder !== view: FocusTrap.focus(view, in: host)
        case (false, let host?) where host.firstResponder === view: _ = host.makeFirstResponder(nil)
        default: break
        }
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

struct CodeEntry: View {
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

    private var codeFont: NSFont {
        let resolved = theme.typography.code.resolve(in: fontContext).ctFont as NSFont
        return NSFont.monospacedDigitSystemFont(ofSize: resolved.pointSize, weight: .regular)
    }

    var body: some View {
        let resolvedPalette = theme.colors.resolved(for: colorScheme, contrast: contrast)
        let normalized = format.normalized(text)
        let tracked = $text.trackingEdits(formFieldEvents)
        let editing = Binding(
            get: { format.normalized(text) },
            set: { typed, transaction in
                (isEnabled ? format.normalized(typed) : nil).map { code in
                    let accepted = format.normalized(text)
                    tracked.transaction(transaction).commit(code)
                    (code.count == format.length && code != accepted && code == text ? onComplete : nil)?(code)
                }
            })
        return Group {
            switch presentation {
            case .inline:
                NativeSingleLineField(
                    text: editing, accessibilityLabel: accessibilityTitle, font: codeFont, textColor: NSColor(cgColor: resolvedPalette[isEnabled ? .primary : .disabled].cgColor) ?? .labelColor,
                    contentType: .oneTimeCode, disableAutocorrection: true, disableWritingTools: true, isEnabled: isEnabled, initiallyFocused: initiallyFocused, isFocused: $isFocused,
                    isComposing: isComposing,
                    commands: NativeFieldCommands(onSubmit: { _ in
                        onSubmit()
                        return true
                    }))
            case .segmented:
                let style = SegmentedCodeTextView.PaletteStyle(
                    surface: NSColor(cgColor: resolvedPalette[.surface].cgColor) ?? .controlBackgroundColor,
                    selected: NSColor(cgColor: resolvedPalette[.selected].cgColor) ?? .selectedContentBackgroundColor,
                    accent: NSColor(cgColor: resolvedPalette[.accent].cgColor) ?? .controlAccentColor, border: NSColor(cgColor: resolvedPalette[.borderSubtle].cgColor) ?? .separatorColor,
                    primary: NSColor(cgColor: resolvedPalette[.primary].cgColor) ?? .labelColor, disabled: NSColor(cgColor: resolvedPalette[.disabled].cgColor) ?? .disabledControlTextColor,
                    cornerRadius: theme.radii.control, hairlineWidth: 1.0 / max(1, displayScale), spacing: metrics.segmentedCellSpacing ?? theme.spacing.xxs,
                    verticalPadding: metrics.segmentedCellVerticalPadding ?? theme.spacing.xs)
                SegmentedCodeFieldHost(
                    text: editing, format: format, accessibilityLabel: accessibilityTitle, font: codeFont, style: style, isRightToLeft: layoutDirection == .rightToLeft, isEnabled: isEnabled,
                    initiallyFocused: initiallyFocused, isFocused: $isFocused, isComposing: isComposing, onSubmit: onSubmit)
            }
        }.onChange(of: text == normalized ? nil : normalized, initial: true) { _, replacement in replacement.map { $text.commit($0) } }
    }
}
