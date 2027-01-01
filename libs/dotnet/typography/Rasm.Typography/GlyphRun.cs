using System.Collections.Generic;
using System.Runtime.InteropServices;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum RunKind {
    Normal,
    TrailingWhitespace,
    Ellipsis,
}

public sealed record GlyphRun {
    private static readonly Comparer<int> s_descending = Comparer<int>.Create(static (first, second) => second.CompareTo(first));

    public SKTypeface Typeface { get; }
    public ReadOnlyMemory<ushort> Glyphs { get; internal init; }
    public ReadOnlyMemory<SKPoint> Positions { get; internal init; }
    public ReadOnlyMemory<float> Advances { get; internal init; }
    public SKFontMetrics Metrics { get; internal init; }
    internal RunKind Kind { get; init; }
    internal float Rise { get; init; }
    internal ResolvedStyle Style { get; }
    internal int Start { get; init; }
    internal int Length => Carets.Length - 1;
    internal byte BidiLevel { get; init; }
    internal ReadOnlyMemory<int> Clusters { get; init; }
    internal ReadOnlyMemory<float> Carets { get; init; }
    internal ReadOnlyMemory<int> Unsafe { get; init; }
    internal Option<(Seq<int> Stops, ushort Glyph, float Bearing, float Ink, float Advance)> Kashida { get; init; }
    internal bool HasColorBitmaps { get; init; }
    internal bool IsTab { get; private init; }

    internal GlyphRun(ResolvedStyle style, SKTypeface typeface) => (Style, Typeface) = (style, typeface);

    public Option<int> Source => Style.Source;
    public float Size { get; internal init; }
    public TextDirection Direction => Bidi.Direction(BidiLevel);
    public float Width => AdvanceTo(End);
    internal float Origin => Direction is TextDirection.RightToLeft ? Carets.Span[^1] : Carets.Span[0];
    internal int End => Start + Length;
    private Comparer<int> Order => Direction is TextDirection.RightToLeft ? s_descending : Comparer<int>.Default;

    // --- [DRAWING]

    public SKFont Font(SKSurfaceProperties? surface = null) => TextRuns.FontAt(Typeface, Size, surface, HasColorBitmaps);

    internal SKTextBlob? Blob(SKSurfaceProperties? surface = null) {
        using SKFont font = Font(surface);
        return SKTextBlob.CreatePositioned(MemoryMarshal.AsBytes(Glyphs.Span), SKTextEncoding.GlyphId, font, Positions.Span);
    }

    internal (Seq<SKRect> Through, Seq<SKRect> Under) Lines(SKTextBlob letters, SKPoint origin) {
        if (Source.IsNone)
            return ([], []);
        TextStyle style = Style.Stated;
        float end = Origin + Width;
        float hairline = float.Min(1f, Size / 10f);
        float thickness = float.Max(hairline, Metrics.UnderlineThickness ?? Size / 20f);
        float beneath = float.Max(thickness, Metrics.UnderlinePosition ?? 0f) - Rise;
        return (
            style.StrikeThrough.IfNone(noneValue: false)
                ? [Stroke(Origin, end, (Metrics.StrikeoutPosition ?? -Metrics.XHeight / 2f) - Rise, float.Max(hairline, Metrics.StrikeoutThickness ?? thickness))] : [],
            style.Underline.IfNone(UnderlineStyle.None) switch {
                UnderlineStyle.None => [],
                UnderlineStyle.Solid => [Stroke(Origin, end, beneath, thickness)],
                UnderlineStyle.Thick => [Stroke(Origin, end, beneath, 2f * thickness)],
                UnderlineStyle.Dashed => toSeq(Enumerable.Range(0, (int)float.Ceiling(Width / (4f * thickness))))
                    .Map(step => Origin + 4f * thickness * step)
                    .Map(left => Stroke(left, float.Min(end, left + 2f * thickness), beneath, thickness, extend: false)).Strict(),
                UnderlineStyle.SkipInk => toSeq(((float[])[Origin, .. letters.GetIntercepts(beneath - thickness / 2f, beneath + thickness)
                        .Select((gap, index) => float.Clamp(gap - float.CosPi(index) * thickness, Origin, end)), end]).Chunk(2))
                    .Choose(segment => segment is [var start, var finish] && start < finish ? Some(Stroke(start, finish, beneath, thickness)) : None).Strict(),
            });

        SKRect Stroke(float start, float finish, float position, float weight, bool extend = true) {
            float cap = extend ? weight / 2f : 0f;
            return new(start - cap + origin.X, position - weight / 2f + origin.Y, finish + cap + origin.X, position + weight / 2f + origin.Y);
        }
    }

    // --- [MEASUREMENT]

    internal float Caret(int index) => Carets.Span[int.Clamp(index - Start, 0, Length)] - Origin;
    internal float AdvanceTo(int offset) => (Carets.Span[offset - Start] - Carets.Span[0]) * (Direction is TextDirection.RightToLeft ? -1f : 1f);

    internal static (float Baseline, float Height) Extent(SKFontMetrics metrics, float lineHeight, float rise = 0f, (float Baseline, float Height) minimum = default) {
        float leading = ((metrics.Descent - metrics.Ascent) * (lineHeight - 1f) + metrics.Leading) / 2f;
        float baseline = float.MaxNumber(minimum.Baseline, leading - metrics.Ascent + rise);
        float descent = float.MaxNumber(minimum.Height - minimum.Baseline, leading + metrics.Descent - rise);
        return (baseline, baseline + descent);
    }

    // --- [PIECES]

    internal bool Cuts(int point)
        => point == Start || point == End || (Clusters.Span.BinarySearch(point, Order) >= 0 && Unsafe.Span.BinarySearch(point, Order) < 0);

    internal GlyphRun Tabbed(float advance, byte level, RunKind kind)
        => this with {
            IsTab = true,
            BidiLevel = level,
            Kind = kind,
            Advances = (float[])[advance],
            Carets = (float[])(Bidi.Direction(level) is TextDirection.RightToLeft ? [advance, 0f] : [0f, advance]),
        };

    internal GlyphRun Slice(int start, int end, RunKind kind) {
        if (start == Start && end == End)
            return Kind == kind ? this : this with { Kind = kind };
        System.Range glyphs = Direction is TextDirection.RightToLeft ? Bound(end)..Bound(start) : Bound(start)..Bound(end);
        return this with {
            Start = start,
            Kind = kind,
            Glyphs = Glyphs[glyphs],
            Positions = Positions[glyphs],
            Advances = Advances[glyphs],
            Clusters = Clusters[glyphs],
            Carets = Carets.Slice(start - Start, end - start + 1),
        };
    }

    private int Bound(int point)
        => (Clusters.Span.BinarySearch(point, Order), Direction) switch {
            ( < 0 and var index, _) => ~index,
            (var index, TextDirection.RightToLeft) => Clusters.Span[index..].IndexOfAnyExcept(point) switch { < 0 => Clusters.Length, var after => index + after },
            (var index, _) => Clusters.Span[..index].LastIndexOfAnyExcept(point) + 1,
        };

    internal GlyphRun Widened(Seq<(int At, float Width, bool Joined)> gaps) {
        if (gaps.IsEmpty)
            return this;
        bool rtl = Direction is TextDirection.RightToLeft;
        float[] carets = new float[Carets.Length];
        foreach ((int at, float width, _) in gaps)
            carets[at - Start - (rtl ? 1 : 0)] += width;
        int stride = rtl ? -1 : 1;
        for (int index = rtl ? Length - 1 : 1; index >= 0 && index <= Length; index += stride)
            carets[index] += carets[index - stride];
        SKPoint[] placed = Positions.ToArray();
        for (int index = 0; index < placed.Length; index++)
            placed[index].X += carets[Clusters.Span[index] - Start];
        for (int index = 0; index < carets.Length; index++)
            carets[index] += Carets.Span[index];
        GlyphRun widened = this with { Carets = carets, Positions = placed };
        if (Kashida.ToNullable() is not { } mark || !gaps.Exists(static gap => gap.Joined))
            return widened;
        float step = float.Min(mark.Ink, mark.Advance);
        Seq<(int Index, float X)> inserts = toSeq(
            from gap in gaps.AsEnumerable()
            where gap.Joined
            let index = Bound(gap.At)
            orderby index
            let count = (int)float.Ceiling(gap.Width / step)
            let middle = carets[gap.At - Start] + gap.Width * (rtl ? 0.5f : -0.5f) - mark.Bearing - mark.Ink / 2f
            from part in Enumerable.Range(0, count)
            select (index, middle + step * (part - (count - 1) / 2f))).Strict();
        return widened with {
            Glyphs = Insert(Glyphs, _ => mark.Glyph),
            Positions = Insert(widened.Positions, part => new SKPoint(part.X, -Rise)),
            Advances = Insert(Advances, _ => mark.Advance),
            Clusters = Insert(Clusters, part => Clusters.Span[rtl ? part.Index : part.Index - 1]),
        };

        ReadOnlyMemory<T> Insert<T>(ReadOnlyMemory<T> source, Func<(int Index, float X), T> value) {
            T[] expanded = new T[source.Length + inserts.Count];
            (int previous, int added) = (0, 0);
            foreach ((int Index, float X) part in inserts) {
                source.Span[previous..part.Index].CopyTo(expanded.AsSpan(previous + added));
                expanded[part.Index + added++] = value(part);
                previous = part.Index;
            }

            source.Span[previous..].CopyTo(expanded.AsSpan(previous + added));
            return expanded;
        }
    }
}
