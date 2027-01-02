public import AppKit
internal import Clocks
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SecretField: View {
    public enum Reveal: Hashable, Sendable {
        case never, untilResigned, untilMasked

        fileprivate var canReveal: Bool { self != .never }
        fileprivate var concealsOnResign: Bool { self == .untilResigned }
    }

    private enum Focus: Hashable { case masked, revealed, toggle }

    private let title: LocalizedStringResource

    @Binding private var text: String

    private let prompt: Text?
    private let contentType: NSTextContentType
    private let reveal: Reveal
    private let copyLifetime: Duration?
    private let pasteboard: NSPasteboard

    @Environment(\.theme) private var theme
    @Environment(\.continuousClock) private var clock
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive

    @State private var isRevealed = false
    @State private var caret: NSRange?
    @State private var selection: TextSelection?
    @State private var place = ViewReference()

    @FocusState private var focus: Focus?

    public init(
        _ title: LocalizedStringResource, text: Binding<String>, prompt: Text? = nil, contentType: NSTextContentType = .password, reveal: Reveal = .untilResigned,
        copyLifetime: Duration? = .seconds(30), pasteboard: NSPasteboard = .general
    ) { (self.title, _text, self.prompt, self.contentType, self.reveal, self.copyLifetime, self.pasteboard) = (title, text, prompt, contentType, reveal, copyLifetime, pasteboard) }

    public var body: some View {
        HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
            Group {
                if isRevealed, reveal.canReveal {
                    TextField(text: $text, selection: $selection, prompt: prompt) { Text(title) }.focused($focus, equals: .revealed).onAppear { focus = caret == nil ? focus : .revealed }
                } else {
                    SecureField(text: $text, prompt: prompt) { Text(title) }.focused($focus, equals: .masked).onAppear { focus = caret == nil ? focus : .masked }
                }
            }.windowAnchor(place.follow).textFieldStyle(.plain).textContentType(contentType).autocorrectionDisabled().writingToolsBehavior(.disabled)

            (text.isEmpty ? nil : copyLifetime).map { lifetime in
                CopyButton(Text(.copySecret)) { pasteboard.writeSecret(text, expiringAfter: lifetime, on: clock.timeline) != nil }.labelStyle(.iconOnly).imageScale(.small).buttonStyle(
                    .surface(in: .circle)
                ).actionPresentation(.icon)
            }
            let toggle: (title: LocalizedStringResource, symbol: String) =
                isRevealed ? (LocalizedStringResource.hideValue, theme.symbols.conceal.name) : (LocalizedStringResource.showValue, theme.symbols.reveal.name)
            !reveal.canReveal
                ? nil
                : IconButton(Text(toggle.title), icon: .system(toggle.symbol)) {
                    let end = NSRange(location: text.utf16.count, length: 0)
                    let range: NSRange? =
                        switch (focus, selection?.indices) {
                        case (.revealed, .selection(let range)?): NSRange(range, in: text)
                        case (.masked, _): maskedEditor?.selectedRange() ?? end
                        case (.toggle, _): nil
                        case (.revealed, _), (nil, _): end
                        }
                    let composing = (focus == .revealed || focus == .masked) && NSTextInputContext.isComposing
                    (caret, isRevealed) = composing ? (caret, isRevealed) : (range, !isRevealed)
                }.imageScale(.small).foregroundStyle(.theme(.secondary)).focused($focus, equals: .toggle).padding(.vertical, -theme.controls.fieldVerticalInset)
        }.fieldFrame().onChange(of: focus) { previous, current in
            switch (current, caret) {
            case (.revealed, let range?):
                selection = Range(range, in: text).map { TextSelection(range: $0) }
                caret = nil
            case (.masked, let range?):
                let editor = maskedEditor
                let length = editor?.string.utf16.count ?? 0
                let lower = min(max(0, range.location), length)
                editor?.setSelectedRange(NSRange(location: lower, length: min(max(0, range.length), length - lower)))
                (selection, caret) = (nil, nil)
            case (.masked, nil), (.revealed, nil), (.toggle, _), (nil, _): conceal(when: reveal.concealsOnResign && current == nil && previous != .masked)
            }
        }.onChange(of: isEnabled && appearsActive) { _, isActive in conceal(when: reveal.concealsOnResign && !isActive) }.onChange(of: reveal) {
            conceal(when: !reveal.canReveal || reveal.concealsOnResign && focus == nil)
        }.onDisappear { conceal(when: reveal.concealsOnResign) }
    }

    private var maskedEditor: NSTextView? {
        place.view.flatMap { anchor in
            let editor = (unsafe anchor.window)?.firstResponder as? NSTextView
            let control = FocusRestoreStack.unwrapResponder(editor)
            let overlaps = control.map { view in anchor.convert(anchor.bounds, to: view).intersects(view.bounds) } == true
            return focus == .masked && overlaps ? editor : nil
        }
    }

    private func conceal(when resigned: Bool) { (isRevealed, caret, selection) = resigned ? (false, nil, nil) : (isRevealed, caret, selection) }
}

@MainActor private final class SecretExpiry {
    var observer: NotificationCenter.ObservationToken?

    func finish(on center: NotificationCenter, clearing board: NSPasteboard?, at revision: Int) {
        switch observer.take() {
        case let token?:
            center.removeObserver(token)
            switch board?.changeCount {
            case revision?: _ = board?.clearContents()
            case .some, nil: return
            }
        case nil: return
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSPasteboard.PasteboardType {
    static let concealed = Self("org.nspasteboard.ConcealedType")
    static let transient = Self("org.nspasteboard.TransientType")
}

extension NSPasteboard {
    @MainActor func writeSecret(
        _ secret: String, expiringAfter lifetime: Duration, on clock: some Clock<Duration> = ContinuousClock(), center: NotificationCenter = .default
    ) -> (revision: Int, expiry: Task<Void, Never>)? {
        replaceText(secret, options: .currentHostOnly, markers: [.concealed, .transient]).map { revision in
            let deadline = clock.now.advanced(by: lifetime)
            let pending = SecretExpiry()
            let expiry = Task { @MainActor in
                let elapsed = (try? await clock.sleep(until: deadline, tolerance: nil)) != nil
                pending.finish(on: center, clearing: elapsed && !Task.isCancelled ? self : nil, at: revision)
            }
            pending.observer = center.addObserver(for: NSApplication.WillTerminateMessage.self) { _ in
                pending.finish(on: center, clearing: expiry.isCancelled ? nil : self, at: revision)
                expiry.cancel()
            }
            return (revision, expiry)
        }
    }
}
