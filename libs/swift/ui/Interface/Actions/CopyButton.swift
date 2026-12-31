internal import AppKit
internal import Clocks
internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CopyButton: View {
    private let title: Text
    private let symbols: (copy: String, copied: String)
    private let feedbackDuration: Duration
    private let copy: @MainActor () -> Bool

    @Environment(\.continuousClock) private var clock

    @State private var copied: UUID?

    public init(_ title: Text? = nil, symbols: (copy: String, copied: String) = ("doc.on.doc", "checkmark"), feedbackDuration: Duration = .seconds(2), copy: @escaping @MainActor () -> Bool) {
        self.title = title ?? Text(.copy)
        self.symbols = symbols
        self.feedbackDuration = feedbackDuration
        self.copy = copy
    }

    public init(
        _ title: Text? = nil, symbols: (copy: String, copied: String) = ("doc.on.doc", "checkmark"), feedbackDuration: Duration = .seconds(2), text: @autoclosure @escaping @MainActor () -> String
    ) { self.init(title, symbols: symbols, feedbackDuration: feedbackDuration) { NSPasteboard.general.replaceText(text()) != nil } }

    public var body: some View {
        Button {
            copied = copy() ? UUID() : nil
        } label: {
            Label {
                title
            } icon: {
                SystemSymbol(copied == nil ? symbols.copy : symbols.copied).resolved.image
            }
        }.help(title).accessibilityValue(Text(.copied), isEnabled: copied != nil).task(id: copied) { [shown = copied] in
            try? await clock.sleep(for: shown == nil ? .zero : feedbackDuration)
            copied = copied == shown ? nil : copied
        }.onDisappear { copied = nil }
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
