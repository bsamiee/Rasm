public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private struct TruncationHelp: ViewModifier {
    let text: Text

    @State private var isCut = false

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            let isTruncated = layouts.contains { $0.layout.isTruncated }
            Color.clear.allowsHitTesting(false).accessibilityHidden(true).onChange(of: isTruncated, initial: true) { _, isTruncated in isCut = isTruncated }
        }.help(isCut ? text : Text(verbatim: ""))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension View { public func helpWhenTruncated(_ text: Text) -> some View { modifier(TruncationHelp(text: text)) } }
