internal import AppKit
internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CopyButton: View {
    private let title: Text
    private let symbols: (copy: SystemSymbol, copied: SystemSymbol)?
    private let feedbackDuration: Duration
    private let copy: @MainActor () -> Bool

    @Environment(\.theme.symbols) private var defaults

    @State private var copied: UUID?

    public init(_ title: Text? = nil, symbols: (copy: SystemSymbol, copied: SystemSymbol)? = nil, feedbackDuration: Duration = .seconds(2), copy: @escaping @MainActor () -> Bool) {
        self.title = title ?? Text(.copy)
        self.symbols = symbols
        self.feedbackDuration = feedbackDuration
        self.copy = copy
    }

    public init(_ title: Text? = nil, symbols: (copy: SystemSymbol, copied: SystemSymbol)? = nil, feedbackDuration: Duration = .seconds(2), text: @autoclosure @escaping @MainActor () -> String) {
        self.init(title, symbols: symbols, feedbackDuration: feedbackDuration) { NSPasteboard.general.replaceText(text()) != nil }
    }

    public var body: some View {
        Button {
            copied = copy() ? UUID() : nil
        } label: {
            Label {
                title
            } icon: {
                (copied == nil ? symbols?.copy ?? defaults.copy : symbols?.copied ?? defaults.selected).resolved.image.accessibilityHidden(true)
            }
        }.help(title).accessibilityValue(Text(.copied), isEnabled: copied != nil).task(id: copied, after: copied.map { _ in feedbackDuration }) { copied = nil }.onDisappear { copied = nil }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NSPasteboard {
    @MainActor func replaceText(_ text: String, options: ContentsOptions = [], markers: [PasteboardType] = []) -> Int? {
        let item = NSPasteboardItem()
        let prepared = item.setString(text, forType: .string) && markers.allSatisfy { item.setData(Data(), forType: $0) }
        let revision = prepared ? prepareForNewContents(with: options) : nil
        return revision.flatMap { writeObjects([item]) && changeCount == $0 ? $0 : nil }
    }
}
