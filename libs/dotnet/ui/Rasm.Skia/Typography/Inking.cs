using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.Skia.Typography;

internal sealed record GlyphInk(SKColorF Color, UnderlineStyle Underline, StrikeThroughStyle StrikeThrough,
    Option<SKColorF> Ground, Option<(SKColorF Color, float Width, float Blur)> Halo) {
    internal bool InheritsColor { get; init; }
    internal Option<SKColorF> UnderlineColor { get; init; }
}

internal sealed record Inking(GlyphInk Plain, Seq<GlyphInk> Spans, Option<float> Stroked, Option<((int Start, int End) Range, SKColorF Color)> Selection) {
    internal GlyphInk Of(Typeset.Run run) => run.Style.Ordinal.Bind(index => Spans.At(index)).IfNone(Plain);
}
