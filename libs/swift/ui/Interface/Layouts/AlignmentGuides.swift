public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum FirstTextMidlineAlignment: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat { (context.height - context[.lastTextBaseline] + context[.firstTextBaseline]) / 2 }
}

private struct FirstTextMidlineGuide: ViewModifier {
    @Environment(\.theme.typography) private var typography
    @Environment(\.font) private var inherited
    @Environment(\.fontResolutionContext) private var fontContext
    @Environment(\.pixelLength) private var pixelLength

    let font: (Typography) -> Font?

    func body(content: Content) -> some View {
        let capHeight = Typography.capHeight(of: font(typography) ?? inherited ?? typography.body, in: fontContext)
        content.alignmentGuide(.firstTextMidline) { [pixelLength] dimensions in (dimensions[.firstTextBaseline] - capHeight / 2).rounded(toPixel: pixelLength) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension CGFloat { package func rounded(toPixel pixelLength: Self) -> Self { pixelLength > 0 ? (self / pixelLength).rounded() * pixelLength : self } }

extension VerticalAlignment { public static let firstTextMidline = VerticalAlignment(FirstTextMidlineAlignment.self) }

extension View {
    public func firstTextMidlineGuide(font: Font? = nil) -> some View { modifier(FirstTextMidlineGuide { _ in font }) }

    public func firstTextMidlineGuide(role: Typography.Role) -> some View { modifier(FirstTextMidlineGuide { $0.font(for: role) }) }
}
