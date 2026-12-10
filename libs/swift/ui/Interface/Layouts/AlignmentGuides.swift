public import Appearance
public import CoreGraphics
public import CoreText
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

private enum FirstTextMidlineAlignment: AlignmentID {
    static func defaultValue(in context: ViewDimensions) -> CGFloat {
        context[VerticalAlignment.center]
    }
}

public enum VerticalTextMetrics: Sendable {
    public static func capHeight(of ctFont: CTFont) -> CGFloat {
        let height = CTFontGetCapHeight(ctFont)
        return height.isFinite && height > 0 ? height : 0
    }

    public static func capHeight(of font: Font, in context: Font.Context) -> CGFloat {
        capHeight(of: font.resolve(in: context).ctFont)
    }

    public static func opticalMidlineOffset(of font: Font, in context: Font.Context) -> CGFloat {
        capHeight(of: font, in: context) * 0.5
    }

    public static func opticalMidlineOffset(for role: Typography.Role, in theme: Theme, context: Font.Context) -> CGFloat {
        theme.typography.opticalCapHeight(for: role, in: context) * 0.5
    }

    public static func snappedToPixel(_ value: CGFloat, pixelLength: CGFloat) -> CGFloat {
        guard value.isFinite, pixelLength.isFinite, pixelLength > 0 else { return value }
        return (value / pixelLength).rounded() * pixelLength
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension VerticalAlignment {
    public static let firstTextMidline = VerticalAlignment(FirstTextMidlineAlignment.self)
}

extension View {
    public func firstTextMidlineGuide(capHeight: CGFloat? = nil) -> some View {
        modifier(FirstTextMidlineGuideModifier(capHeight: capHeight))
    }

    public func alignmentGuideOffset(_ alignment: HorizontalAlignment, offset: CGFloat) -> some View {
        modifier(AlignmentGuideOffsetModifier(alignment, offset: offset))
    }

    public func alignmentGuideOffset(_ alignment: VerticalAlignment, offset: CGFloat) -> some View {
        modifier(AlignmentGuideOffsetModifier(alignment, offset: offset))
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct FirstTextMidlineGuideModifier: ViewModifier {
    private let explicitCapHeight: CGFloat?
    @Environment(\.theme) private var theme
    @Environment(\.font) private var font
    @Environment(\.fontResolutionContext) private var fontResolutionContext
    @Environment(\.pixelLength) private var pixelLength

    public init(capHeight: CGFloat? = nil) {
        explicitCapHeight = capHeight.flatMap { value in value.isFinite && value > 0 ? value : nil }
    }

    public func body(content: Content) -> some View {
        let capHeight = explicitCapHeight ?? resolvedCapHeight
        let pixel = pixelLength
        content.alignmentGuide(.firstTextMidline) { dimensions in
            let baseline = dimensions[.firstTextBaseline]
            let raw = baseline.isFinite ? baseline - capHeight * 0.5 : dimensions[VerticalAlignment.center]
            return VerticalTextMetrics.snappedToPixel(raw, pixelLength: pixel)
        }
    }

    private var resolvedCapHeight: CGFloat {
        font.map { current in VerticalTextMetrics.capHeight(of: current, in: fontResolutionContext) }
            ?? theme.typography.opticalCapHeight(for: .body, in: fontResolutionContext)
    }
}

public struct AlignmentGuideOffsetModifier: ViewModifier {
    private enum Guide {
        case horizontal(HorizontalAlignment)
        case vertical(VerticalAlignment)
    }

    private let guide: Guide
    private let offset: CGFloat

    public init(_ alignment: HorizontalAlignment, offset: CGFloat) {
        guide = .horizontal(alignment)
        self.offset = offset.isFinite ? offset : 0
    }

    public init(_ alignment: VerticalAlignment, offset: CGFloat) {
        guide = .vertical(alignment)
        self.offset = offset.isFinite ? offset : 0
    }

    public func body(content: Content) -> some View {
        switch guide {
            case .horizontal(let alignment):
                content.alignmentGuide(alignment) { dimensions in
                    dimensions[alignment] + offset
                }
            case .vertical(let alignment):
                content.alignmentGuide(alignment) { dimensions in
                    dimensions[alignment] + offset
                }
        }
    }
}
