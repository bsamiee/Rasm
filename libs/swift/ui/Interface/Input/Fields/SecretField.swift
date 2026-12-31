public import AppKit
internal import Color
public import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SecretField: View {
    public enum Reveal: Hashable, Sendable { case never, untilResigned, untilMasked }

    private enum Focus: Hashable { case masked, revealed, toggle }

    private let title: LocalizedStringResource

    @Binding private var text: String

    private let prompt: Text?
    private let contentType: NSTextContentType
    private let reveal: Reveal
    private let copyLifetime: Duration?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive

    @State private var isRevealed = false
    @State private var caret: NSRange?
    @State private var place = ViewReference()

    @FocusState private var focus: Focus?

    public init(
        _ title: LocalizedStringResource, text: Binding<String>, prompt: Text? = nil, contentType: NSTextContentType = .password, reveal: Reveal = .untilResigned,
        copyLifetime: Duration? = .seconds(30)
    ) { (self.title, _text, self.prompt, self.contentType, self.reveal, self.copyLifetime) = (title, text, prompt, contentType, reveal, copyLifetime) }

    public var body: some View {
        HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
            Group {
                if isRevealed {
                    TextField(text: $text, prompt: prompt) { Text(title) }.focused($focus, equals: .revealed).onAppear { focus = caret == nil ? focus : .revealed }
                } else {
                    SecureField(text: $text, prompt: prompt) { Text(title) }.focused($focus, equals: .masked).onAppear { focus = caret == nil ? focus : .masked }
                }
            }.windowAnchor(place.follow).textFieldStyle(.plain).textContentType(contentType).autocorrectionDisabled().writingToolsBehavior(.disabled)

            (text.isEmpty ? nil : copyLifetime).map { lifetime in
                CopyButton(Text(.copySecret)) { NSPasteboard.general.writeSecret(text, expiringAfter: lifetime) != nil }.labelStyle(.iconOnly).imageScale(.small).buttonStyle(.surface(in: .circle))
                    .actionPresentation(.icon)
            }
            let toggle: (title: LocalizedStringResource, symbol: String) = isRevealed ? (LocalizedStringResource.hideValue, "eye.slash") : (LocalizedStringResource.showValue, "eye")
            reveal == .never
                ? nil
                : IconButton(toggle.title, systemImage: toggle.symbol) {
                    let (active, end) = (editor, NSRange(location: text.utf16.count, length: 0))
                    (caret, isRevealed) = active?.hasMarkedText() == true ? (caret, isRevealed) : (active?.selectedRange() ?? (focus == nil ? end : nil), !isRevealed)
                }.imageScale(.small).foregroundStyle(.theme(.secondary)).focused($focus, equals: .toggle).padding(.vertical, -theme.controls.fieldVerticalInset)
        }.fieldFrame().onChange(of: focus) { previous, current in
            switch (current, caret) {
            case (.masked, let range?), (.revealed, let range?):
                editor.map { editor in Range(range).map { editor.setSelectedRange(NSRange($0.clamped(to: 0..<editor.string.utf16.count))) } }
                caret = nil
            default: conceal(when: reveal == .untilResigned && current == nil && previous != .masked)
            }
        }.onChange(of: isEnabled && appearsActive) { _, isActive in conceal(when: reveal == .untilResigned && !isActive) }.onChange(of: reveal) { conceal(when: reveal == .never) }
    }

    private var editor: NSTextView? { focus == .masked || focus == .revealed ? (unsafe place.view?.window)?.firstResponder as? NSTextView : nil }

    private func conceal(when resigned: Bool) { (isRevealed, caret) = (isRevealed && !resigned, resigned ? nil : caret) }
}

@MainActor private final class SecretExpiry {
    var observer: NotificationCenter.ObservationToken?

    func finish(on center: NotificationCenter, clearing board: NSPasteboard?, at revision: Int) {
        observer.take().map { token in
            center.removeObserver(token)
            _ = (board?.changeCount == revision ? board : nil)?.clearContents()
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
