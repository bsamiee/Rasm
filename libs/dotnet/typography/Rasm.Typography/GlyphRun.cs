using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.InteropServices;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RunKind {
    Normal,
    TrailingWhitespace,
    Ellipsis,
}

public sealed record TextRule(Seq<SKRect> Strokes, bool Under);

public sealed record GlyphRun {
    private static readonly Comparer<int> s_descending = Comparer<int>.Create(static (first, second) => second.CompareTo(first));

    internal GlyphRun(TextStyle style, SKTypeface typeface) => (Style, Typeface) = (style, typeface);

    public SKTypeface Typeface { get; }
    public RunKind Kind { get; internal init; }
    public ReadOnlyMemory<ushort> Glyphs { get; internal init; }
    public ReadOnlyMemory<SKPoint> Positions { get; internal init; }
    public ReadOnlyMemory<float> Advances { get; internal init; }
    public SKFontMetrics Metrics { get; internal init; }
    public float Rise { get; internal init; }
    public Option<int> Source => Style.Source;
    public float Size => Style.FontSize * Em;
    public TextDirection Direction => Bidi.Direction(BidiLevel);
    public float Width => AdvanceTo(End);
    public float Origin => Direction is TextDirection.RightToLeft ? Carets.Span[^1] : Carets.Span[0];

    internal TextStyle Style { get; }
    internal int Start { get; init; }
    internal int Length { get; init; }
    internal byte BidiLevel { get; init; }
    internal ReadOnlyMemory<int> Clusters { get; init; }
    internal ReadOnlyMemory<float> Carets { get; init; }
    internal ReadOnlyMemory<int> Unsafe { get; init; }
    internal ReadOnlyMemory<int> Joins { get; init; }
    internal float Em { get; init; }
    internal bool HasColorBitmaps { get; init; }
    internal bool IsTab { get; private init; }
    internal int End => Start + Length;

    private float Leading => ((Metrics.Descent - Metrics.Ascent) * (Style.LineHeight - 1f) + Metrics.Leading) / 2f;
    private Comparer<int> Order => Direction is TextDirection.RightToLeft ? s_descending : Comparer<int>.Default;

    public bool Equals([NotNullWhen(true)] GlyphRun? other)
        => other is not null && Equals(Typeface, other.Typeface) && Size.CompareTo(other.Size) is 0 && Glyphs.Equals(other.Glyphs) && Positions.Equals(other.Positions);

    public override int GetHashCode() => HashCode.Combine(Typeface, Size, Glyphs, Positions);

    // --- [DRAWING]

    public SKFont Font(SKSurfaceProperties? surface = null) => TextRuns.FontAt(Typeface, Size, surface, HasColorBitmaps);

    public Option<SKTextBlob> Blob(SKSurfaceProperties? surface = null) {
        using SKFont font = Font(surface);
        return Optional(SKTextBlob.CreatePositioned(MemoryMarshal.AsBytes(Glyphs.Span), SKTextEncoding.GlyphId, font, Positions.Span));
    }

    public Seq<TextRule> Rules(UnderlineStyle underline, StrikeThroughStyle strikeThrough) {
        float end = Origin + Width;
        float hairline = float.Min(1f, Size / 10f);
        float thickness = float.Max(hairline, Metrics.UnderlineThickness ?? Size / 20f);
        float beneath = float.Max(thickness, Metrics.UnderlinePosition ?? 0f) - Rise;
        return (strikeThrough is StrikeThroughStyle.None ? [] : Seq(new TextRule([Stroke(Origin, end,
                (Metrics.StrikeoutPosition ?? -Metrics.XHeight / 2f) - Rise, float.Max(hairline, Metrics.StrikeoutThickness ?? thickness))], Under: false)))
            + (underline switch {
                UnderlineStyle.None => [],
                UnderlineStyle.Solid or UnderlineStyle.ImeConverted => Seq(new TextRule([Stroke(Origin, end, beneath, thickness)], Under: true)),
                UnderlineStyle.ImeTargetConverted => Seq(new TextRule([Stroke(Origin, end, beneath, 2f * thickness)], Under: true)),
                UnderlineStyle.ImeInput => Seq(new TextRule(toSeq(Enumerable.Range(0, (int)float.Ceiling(Width / (4f * thickness))))
                    .Map(step => Origin + 4f * thickness * step)
                    .Map(left => new SKRect(left, beneath - thickness / 2f, float.Min(end, left + 2f * thickness), beneath + thickness / 2f)).Strict(), Under: true)),
                UnderlineStyle.Gapped => Seq(new TextRule(Between(beneath, thickness).Map(gap => Stroke(gap.Start, gap.End, beneath, thickness)).Strict(), Under: true)),
            });

        Seq<(float Start, float End)> Between(float position, float weight)
            => Blob().Map(blob => {
                using (blob)
                    return toSeq(((float[])[Origin, .. blob.GetIntercepts(position - weight / 2f, position + weight)
                            .Select((gap, index) => float.Clamp(gap - float.CosPi(index) * weight, Origin, end)), end])
                        .Chunk(2)).Choose(static segment => segment is [var start, var finish] && start < finish ? Some((start, finish)) : None).Strict();
            }).IfNone([]);

        static SKRect Stroke(float start, float finish, float position, float weight)
            => new(start - weight / 2f, position - weight / 2f, finish + weight / 2f, position + weight / 2f);
    }

    // --- [MEASUREMENT]

    internal float Caret(int index) => Carets.Span[int.Clamp(index - Start, 0, Length)] - Origin;

    internal float AdvanceTo(int offset) => (Carets.Span[offset - Start] - Carets.Span[0]) * (Direction is TextDirection.RightToLeft ? -1f : 1f);

    internal static (float Baseline, float Height) Extent(IEnumerable<GlyphRun> runs, (float Baseline, float Height) fallback)
        => runs.Aggregate(fallback, static (size, run) => {
            float baseline = float.MaxNumber(size.Baseline, run.Leading - run.Metrics.Ascent + run.Rise);
            float descent = float.MaxNumber(size.Height - size.Baseline, run.Leading + run.Metrics.Descent - run.Rise);
            return (baseline, baseline + descent);
        });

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
        bool full = start == Start && end == End;
        System.Range glyphs = full ? System.Range.All : Direction is TextDirection.RightToLeft ? Bound(end)..Bound(start) : Bound(start)..Bound(end);
        return full
            ? Kind == kind ? this : this with { Kind = kind }
            : this with {
                Start = start,
                Length = end - start,
                Glyphs = Glyphs[glyphs],
                Positions = Positions[glyphs],
                Advances = Advances[glyphs],
                Clusters = Clusters[glyphs],
                Carets = Carets.Slice(start - Start, end - start + 1),
                Kind = kind,
            };

        int Bound(int point)
            => (Clusters.Span.BinarySearch(point, Order), Direction) switch {
                ( < 0 and var index, _) => ~index,
                (var index, TextDirection.RightToLeft) => Clusters.Span[index..].IndexOfAnyExcept(point) switch { < 0 => Clusters.Length, var after => index + after },
                (var index, _) => Clusters.Span[..index].LastIndexOfAnyExcept(point) + 1,
            };
    }

    internal GlyphRun Widened(Seq<(int At, float Width, bool Joined)> gaps) {
        const int Kashida = 0x0640;
        if (gaps.IsEmpty)
            return this;
        float[] carets = [.. Carets.ToArray().Select((x, index) => x + Shift(Start + index))];
        SKPoint[] placed = [.. Positions.ToArray().Zip(Clusters.ToArray(), (at, cluster) => new SKPoint(at.X + Shift(cluster), at.Y))];
        using SKFont font = Font();
        ushort glyph = font.GetGlyph(Kashida);
        float advance = font.GetGlyphWidths((ReadOnlySpan<ushort>)[glyph])[0];
        Seq<(float X, float Step)> kashidas = advance > 0f ? gaps.Filter(static gap => gap.Joined).Bind(gap => {
            int count = int.Max(1, (int)float.Ceiling(gap.Width / advance));
            float step = gap.Width / count;
            return toSeq(Range(0, count)).Map(index => (X: carets[gap.At - Start] + index * step - (advance - step) / 2f, Step: step));
        }).Strict() : [];
        return this with {
            Carets = carets,
            Glyphs = (ushort[])[.. Glyphs.Span, .. kashidas.Map(_ => glyph)],
            Positions = (SKPoint[])[.. placed, .. kashidas.Map(kashida => new SKPoint(kashida.X, -Rise))],
            Advances = (float[])[.. Advances.Span, .. kashidas.Map(static kashida => kashida.Step)],
        };

        float Shift(int offset) => gaps.Sum(gap => gap.At <= offset == Direction is TextDirection.LeftToRight ? gap.Width : 0f);
    }
}
