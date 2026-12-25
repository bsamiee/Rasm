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
    @FocusState private var focus: Focus?

    public init(
        _ title: LocalizedStringResource, text: Binding<String>, prompt: Text? = nil, contentType: NSTextContentType = .password, reveal: Reveal = .untilResigned,
        copyLifetime: Duration? = .seconds(30)
    ) { (self.title, _text, self.prompt, self.contentType, self.reveal, self.copyLifetime) = (title, text, prompt, contentType, reveal, copyLifetime) }

    public var body: some View {
        HStack(spacing: theme.field.spacing ?? theme.spacing.xs) {
            Group {
                switch isRevealed {
                case true: TextField(text: $text, prompt: prompt) { Text(title) }.focused($focus, equals: .revealed).onAppear { focus = caret == nil ? focus : .revealed }
                case false: SecureField(text: $text, prompt: prompt) { Text(title) }.focused($focus, equals: .masked).onAppear { focus = caret == nil ? focus : .masked }
                }
            }.textFieldStyle(.plain).textContentType(contentType).autocorrectionDisabled().writingToolsBehavior(.disabled)

            (text.isEmpty ? nil : copyLifetime).map { lifetime in CopyButton(Text("Copy secret", bundle: .module)) { NSPasteboard.general.writeSecret(text, expiringAfter: lifetime) != nil }.labelStyle(.iconOnly).imageScale(.small).buttonStyle(.surface(in: .circle)).actionPresentation(.icon) }
            let toggle: (title: LocalizedStringResource, symbol: String) =
                isRevealed ? (LocalizedStringResource("Hide value", bundle: .module), "eye.slash") : (LocalizedStringResource("Show value", bundle: .module), "eye")
            reveal == .never
                ? nil
                : IconButton(toggle.title, systemImage: toggle.symbol) { (caret, isRevealed) = (editor?.selectedRange() ?? NSRange(location: text.utf16.count, length: 0), !isRevealed) }.imageScale(
                    .small
                ).foregroundStyle(.theme(.secondary)).focused($focus, equals: .toggle).padding(.vertical, -theme.controls.fieldVerticalInset)
        }.fieldFrame().onChange(of: focus) { previous, current in
            switch (current, caret) {
            case (.masked, let range?), (.revealed, let range?):
                editor?.setSelectedRange(range)
                caret = nil
            default: conceal(when: reveal == .untilResigned && current == nil && previous != .masked)
            }
        }.onChange(of: isEnabled && appearsActive) { _, isActive in conceal(when: reveal == .untilResigned && !isActive) }.onChange(of: reveal) { conceal(when: reveal == .never) }
    }

    private var editor: NSTextView? { NSApp.keyWindow?.firstResponder as? NSTextView }

    private func conceal(when resigned: Bool) { (isRevealed, caret) = (isRevealed && !resigned, resigned ? nil : caret) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSPasteboard.PasteboardType {
    static let concealed = Self("org.nspasteboard.ConcealedType")
    static let transient = Self("org.nspasteboard.TransientType")
}

extension NSPasteboard {
    @MainActor func writeSecret(_ secret: String, expiringAfter lifetime: Duration, on clock: some Clock<Duration> = ContinuousClock()) -> Int? {
        let item = NSPasteboardItem()
        item.setString(secret, forType: .string)
        [.concealed, .transient].forEach { item.setData(Data(), forType: $0) }
        prepareForNewContents(with: .currentHostOnly)
        let revision = writeObjects([item]) ? changeCount : nil
        let expiration = clock.now.advanced(by: lifetime)
        return revision.map { revision in
            let clear: @MainActor () -> Void = { (self.changeCount == revision ? self : nil)?.clearContents() }
            let quitting = NotificationCenter.default.addObserver(for: NSApplication.WillTerminateMessage.self) { _ in clear() }
            Task {
                defer { NotificationCenter.default.removeObserver(quitting) }
                switch await Result(catching: { try await clock.sleep(until: expiration, tolerance: nil) }) {
                case .success: clear()
                case .failure: ()
                }
            }
            return revision
        }
    }
}
