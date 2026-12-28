using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using Rasm.Skia.Layout;
using SkiaSharp;

namespace Rasm.Skia.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class TextSource(string text, TextDirection baseDirection, Shaping shaping, CultureInfo culture, Seq<(int Start, int Length, TextStyle Style)> styles) {
    private readonly Lazy<Seq<int>> _words = new(() => text.Length is 0 ? [] : shaping.WordBreaks(text, culture));
    private readonly Lazy<Seq<int>> _graphemes = new(() => Shaping.GraphemeBreaks(text));

    internal string Text => text;
    internal TextDirection BaseDirection => baseDirection;
    internal int Length => Text.Length;
    internal Seq<int> WordBoundaries => _words.Value;
    internal Seq<int> GraphemeBoundaries => _graphemes.Value;

    internal static Option<Typeset> Matching(string text, Option<Typeset> typeset)
        => typeset.Filter(set => string.Equals(set.Source.Text, text, StringComparison.Ordinal));

    internal static Seq<int> Graphemes(string text, Option<Typeset> typeset)
        => Matching(text, typeset).Map(static set => set.Source.GraphemeBoundaries).IfNone(() => Shaping.GraphemeBreaks(text));

    internal static int GraphemeAt(Seq<int> boundaries, int offset, bool after = false) {
        ReadOnlySpan<int> edges = boundaries.AsSpan();
        return edges[after ? edges.UpperBound(offset - 1) : edges.UpperBound(offset) - 1];
    }

    internal Option<TextStyle> StyleAt(int utf16Index)
        => styles.Find(run => utf16Index >= run.Start && utf16Index < run.Start + run.Length)
            .Map(static run => run.Style);

    public override string ToString() => Text;
}

internal sealed class Typeset(Paragraph paragraph, float width, Seq<Typeset.Line> lines, bool truncated) {
    internal sealed record Run(int Start, int Length, TextStyle Style, SKTypeface Typeface, byte BidiLevel,
        ReadOnlyMemory<ushort> Glyphs, ReadOnlyMemory<SKPoint> Positions, ReadOnlyMemory<float> Advances, ReadOnlyMemory<int> Clusters, ReadOnlyMemory<float> Carets,
        ReadOnlyMemory<int> Unsafe, ReadOnlyMemory<int> Joins, SKFontMetrics Metrics, float Em = 1f, float Rise = 0f, RunKind Kind = RunKind.Normal,
        bool HasColorBitmaps = false) {
        private static readonly Comparer<int> s_descending = Comparer<int>.Create(static (first, second) => second.CompareTo(first));
        internal bool IsTab { get; private init; }
        internal TextDirection Direction => Bidi.Direction(BidiLevel);
        internal int End => Start + Length;
        internal float Width => AdvanceTo(End);
        internal float Origin => Direction is TextDirection.RightToLeft ? Carets.Span[^1] : Carets.Span[0];
        internal float FontSize => Style.FontSize * Em;
        internal float Leading => ((Metrics.Descent - Metrics.Ascent) * (Style.LineHeight - 1f) + Metrics.Leading) / 2f;

        private Comparer<int> Order => Direction is TextDirection.RightToLeft ? s_descending : Comparer<int>.Default;

        internal SKFont OpenFont() => TextRuns.FontAt(Typeface, FontSize, embeddedBitmaps: HasColorBitmaps);

        public bool Equals([NotNullWhen(true)] Run? other)
            => other is not null && Equals(Typeface, other.Typeface) && FontSize.CompareTo(other.FontSize) is 0 && Glyphs.Equals(other.Glyphs) && Positions.Equals(other.Positions);

        public override int GetHashCode() => HashCode.Combine(Typeface, FontSize, Glyphs, Positions);

        internal float Caret(int index) => Carets.Span[int.Clamp(index - Start, 0, Length)] - Origin;

        internal float AdvanceTo(int offset) => (Carets.Span[offset - Start] - Carets.Span[0]) * (Direction is TextDirection.RightToLeft ? -1f : 1f);

        internal bool Cuts(int point)
            => point == Start || point == End || (Clusters.Span.BinarySearch(point, Order) >= 0 && Unsafe.Span.BinarySearch(point, Order) < 0);

        internal Run Tabbed(float advance, byte level, RunKind kind)
            => this with {
                IsTab = true,
                BidiLevel = level,
                Kind = kind,
                Advances = (float[])[advance],
                Carets = (float[])(Bidi.Direction(level) is TextDirection.RightToLeft ? [advance, 0f] : [0f, advance]),
            };

        internal Run Widened(Seq<(int At, float Width, bool Joined)> gaps) {
            const int Kashida = 0x0640;
            if (gaps.IsEmpty)
                return this;
            float[] carets = [.. Carets.ToArray().Select((x, index) => x + Shift(Start + index))];
            SKPoint[] placed = [.. Positions.ToArray().Zip(Clusters.ToArray(), (at, cluster) => new SKPoint(at.X + Shift(cluster), at.Y))];
            using SKFont font = OpenFont();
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

        internal Run Slice(int start, int end, RunKind kind) {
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
    }

    internal sealed record Line(Seq<(Run Run, float X)> Runs, int Start, int End, float Y, float Width, (float Baseline, float Height) Metrics, bool HardBreak = false) {
        internal float Bottom => Y + Metrics.Height;
        internal float Baseline => Y + Metrics.Baseline;
        internal SKRect Box((Run Run, float X) held) => SKRect.Create(held.X, Y, held.Run.Width, Metrics.Height);

        internal int ContentEnd(string text) {
            int end = End;
            while (HardBreak && end > Start && Paragraph.IsHardBreakChar(text, end - 1))
                end--;
            return end;
        }

        internal TextHit HitTest(float x, Paragraph paragraph) {
            int contentEnd = ContentEnd(paragraph.DisplayText);
            return (Over(x, paragraph, contentEnd) || Beside(x)).Map(hit => {
                int point = int.Min(hit.Index, contentEnd);
                CaretAffinity affinity = hit.Trailing || (point == End && !HardBreak) ? CaretAffinity.Trailing : CaretAffinity.Leading;
                return new TextHit(point, hit.Trailing, affinity, 0) { Character = hit.Over };
            }).IfNone(() => new TextHit(Start, Trailing: false, CaretAffinity.Leading, 0));
        }

        private Option<(int Index, Option<int> Over, bool Trailing)> Over(float x, Paragraph paragraph, int contentEnd)
            => Runs.Find(held => held.Run.Kind is not RunKind.Ellipsis && x >= held.X && x < held.X + held.Run.Width).Bind(held => {
                ReadOnlySpan<int> graphemes = paragraph.DisplayBoundaries;
                int[] edges = [held.Run.Start, .. graphemes[graphemes.UpperBound(held.Run.Start)..graphemes.UpperBound(held.Run.End - 1)], held.Run.End];
                return toSeq(Enumerable.Range(1, edges.Length - 1))
                    .Map(index => (From: edges[index - 1], To: edges[index], Lead: held.X + held.Run.Caret(edges[index - 1]), Trail: held.X + held.Run.Caret(edges[index])))
                    .Find(cell => x >= float.Min(cell.Lead, cell.Trail) && x < float.Max(cell.Lead, cell.Trail))
                    .Map(cell => (x < float.Lerp(cell.Lead, cell.Trail, 0.5f)) == (held.Run.Direction is TextDirection.LeftToRight) || cell.From >= contentEnd
                        ? (cell.From, Some(cell.From), false) : (cell.To, Some(cell.From), true));
            });

        private Option<(int Index, Option<int> Over, bool Trailing)> Beside(float x)
            => Runs.Filter(static held => held.Run.Kind is not RunKind.Ellipsis)
                .Map(held => {
                    bool before = (x < held.X) == (held.Run.Direction is TextDirection.LeftToRight);
                    return (Index: before ? held.Run.Start : held.Run.End, Distance: float.Abs((x < held.X ? held.X : held.X + held.Run.Width) - x), Trailing: !before);
                })
                .AsEnumerable().OrderBy(static edge => edge.Distance)
                .Select(static edge => Some((edge.Index, Option<int>.None, edge.Trailing))).FirstOrDefault();

        internal static (float Baseline, float Height) Measure(IEnumerable<Run> runs, (float Baseline, float Height) fallback)
            => runs.Aggregate(fallback, static (size, run) => {
                float baseline = float.MaxNumber(size.Baseline, run.Leading - run.Metrics.Ascent + run.Rise);
                float descent = float.MaxNumber(size.Height - size.Baseline, run.Leading + run.Metrics.Descent - run.Rise);
                return (baseline, baseline + descent);
            });
    }

    private readonly Lazy<Seq<(Run Run, SKPoint Origin)>> _glyphs = new(() => lines.Bind(line => line.Runs
        .Filter(static held => held.Run.Kind is not RunKind.TrailingWhitespace && held.Run.Glyphs.Length > 0)
        .Map(held => (held.Run, new SKPoint(held.X - held.Run.Origin, line.Baseline)))).Strict());

    private readonly Lazy<int[]> _lineEnds = new(() => [.. lines.Map(static line => line.End)]);
    private readonly Lazy<float[]> _lineBottoms = new(() => [.. lines.Map(static line => line.Bottom)]);

    internal SKSize Size { get; } = new(lines.Map(static line => line.Width).Max(0f), lines.Last.Map(static line => line.Bottom).IfNone(0f));

    internal Map<int, Seq<((int Start, int End) Range, SKRect Bounds)>> Parts { get; } = toMap(
        (from line in lines.AsEnumerable()
         from held in line.Runs.AsEnumerable()
         where held.Run.Kind is RunKind.Normal
         from head in held.Run.Style.Part.ToSeq().AsEnumerable()
         select (Head: head, Laid: ((paragraph.ToSource(held.Run.Start), paragraph.ToSource(held.Run.End)), Bounds: line.Box(held))))
        .GroupBy(static run => run.Head, static run => run.Laid)
        .Select(static part => (part.Key, toSeq(part).Strict())));

    internal Paragraph Paragraph => paragraph;
    internal TextSource Source => paragraph.Source;
    internal float Width => width;
    internal Seq<Line> Lines => lines;
    internal Seq<(Run Run, SKPoint Origin)> Glyphs => _glyphs.Value;
    internal float PathOutset => PathCache.Value;
    internal bool Truncated => truncated;

    internal SKRect InkBounds => BoundsCache.Value;

    internal SKRect Overhang
        => new(float.Max(0f, -InkBounds.Left), float.Max(0f, -InkBounds.Top),
            float.Max(0f, InkBounds.Right - Size.Width), float.Max(0f, InkBounds.Bottom - Size.Height));

    private Lazy<SKRect> BoundsCache => field ??= new(() => GlyphGeometry.Bounds(Glyphs));

    private Lazy<float> PathCache => field ??= new(() => GlyphGeometry.PathOutset(this));

    internal TextDirection DirectionAt(int sourceOffset) => paragraph.DirectionAt(paragraph.ToDisplay(sourceOffset));

    internal Option<float> At(Baseline baseline)
        => Lines.At(baseline.Line.GetOffset(Lines.Count)).Map(line => line.Baseline - paragraph.CapHeight * (float)baseline.Rise);

    internal Option<int> PartAt(SKPoint local)
        => Parts.IsEmpty
            ? None
            : HitTest(local).Character.Bind(Source.StyleAt).Bind(static style => style.Part);

    internal TextCaret CaretAt(int index, CaretAffinity affinity = CaretAffinity.Leading)
        => CaretAtDisplay(paragraph.ToDisplay(index), affinity);

    private TextCaret CaretAtDisplay(int displayOffset, CaretAffinity affinity) {
        int offset = int.Clamp(displayOffset, 0, paragraph.DisplayText.Length);
        float box = float.IsFinite(width) ? width : Size.Width;
        if (Lines.IsEmpty)
            return new TextCaret(SKRect.Create(Paragraph.Lean * box, 0f, 0f, Paragraph.EmptyLineMetrics.Height), None, 0,
                Source.BaseDirection is TextDirection.RightToLeft, Paragraph.EmptyLineMetrics.Baseline);
        int lineIndex = System.Array.BinarySearch(_lineEnds.Value, offset) switch {
            < 0 and var after => int.Min(~after, Lines.Count - 1),
            var exact when affinity is CaretAffinity.Trailing && !Lines[exact].HardBreak => exact,
            var exact => int.Min(exact + 1, Lines.Count - 1),
        };
        Line line = Lines[lineIndex];
        Seq<(Run Run, float X)> runs = line.Runs.Filter(static held => held.Run.Kind is not RunKind.Ellipsis);
        Option<(float X, bool Rtl)> leading = runs.Find(held => offset >= held.Run.Start && offset < held.Run.End).Map(AnchorOf);
        Option<(float X, bool Rtl)> trailing = runs.Find(held => offset == held.Run.End).Map(AnchorOf);
        (Option<(float X, bool Rtl)> primary, Option<(float X, bool Rtl)> alternate) = affinity switch {
            CaretAffinity.Leading => (leading, trailing),
            CaretAffinity.Trailing => (trailing, leading),
        };
        (float x, bool rtl) = (primary | alternate).IfNone(() => (Paragraph.LeanAt(line.Start) * (box - line.Width), Paragraph.DirectionAt(line.Start) is TextDirection.RightToLeft));
        return new TextCaret(Frame(x), alternate.Filter(edge => edge.Rtl != rtl && edge.X != x).Map(edge => Frame(edge.X)), lineIndex, rtl, line.Baseline);

        SKRect Frame(float at) => SKRect.Create(at, line.Y, 0f, line.Metrics.Height);
        (float X, bool Rtl) AnchorOf((Run Run, float X) held)
            => (held.X + held.Run.Caret(offset), held.Run.Direction is TextDirection.RightToLeft);
    }

    internal Seq<SKRect> SelectionRects(int start, int end) {
        (int lo, int hi) = (paragraph.ToDisplay(int.Min(start, end)), paragraph.ToDisplay(int.Max(start, end)));
        return lo >= hi || Lines.IsEmpty ? [] : Lines.Skip(_lineEnds.Value.UpperBound(lo)).TakeWhile(line => line.Start < hi).Bind(Selected).Strict();

        Seq<SKRect> Selected(Line line) {
            IEnumerable<(float Left, float Right)> segments =
                from held in line.Runs.AsEnumerable()
                where held.Run.Kind is not RunKind.Ellipsis && lo < held.Run.End && held.Run.Start < hi
                let a = held.X + held.Run.Caret(int.Max(held.Run.Start, lo))
                let b = held.X + held.Run.Caret(int.Min(held.Run.End, hi))
                where a != b
                orderby float.Min(a, b)
                select (float.Min(a, b), float.Max(a, b));
            return toSeq(segments).Fold(Seq<SKRect>(), (rects, segment) =>
                rects.Last.Filter(last => segment.Left <= last.Right).Match(
                    Some: last => rects.Take(rects.Count - 1).Add(new SKRect(last.Left, last.Top, float.Max(last.Right, segment.Right), last.Bottom)),
                    None: () => rects.Add(new SKRect(segment.Left, line.Y, segment.Right, line.Bottom))));
        }
    }

    internal SKRect FirstVisualLineBounds(int start, int end) {
        Seq<SKRect> selected = SelectionRects(start, end);
        return selected.Head.Map(first => selected.TakeWhile(rect => rect.Top.CompareTo(first.Top) is 0).Fold(first, SKRect.Union))
            .IfNone(() => CaretAt(int.Min(start, end), CaretAffinity.Leading).Primary);
    }

    internal TextHit HitTest(SKPoint at) {
        if (Lines.IsEmpty)
            return new TextHit(0, Trailing: false, CaretAffinity.Leading, 0);
        int index = int.Min(_lineBottoms.Value.UpperBound(at.Y), Lines.Count - 1);
        Line line = Lines[index];
        TextHit hit = line.HitTest(at.X, paragraph);
        return hit with {
            Offset = TextSource.GraphemeAt(Source.GraphemeBoundaries, paragraph.ToSource(hit.Offset), after: hit.Trailing),
            Line = index,
            Character = hit.Character.Filter(_ => at.Y >= line.Y && at.Y < line.Bottom)
                .Map(over => TextSource.GraphemeAt(Source.GraphemeBoundaries, paragraph.ToSource(over))),
        };
    }

    internal (int Start, int End) LineRange(int sourceOffset, CaretAffinity affinity) => SourceRange(Lines[CaretAt(sourceOffset, affinity).Line]);

    internal (int Start, int End) SourceRange(Line line) => (paragraph.ToSource(line.Start), paragraph.ToSource(line.ContentEnd(paragraph.DisplayText)));

    internal (int Offset, CaretAffinity Affinity) StepVisual(int sourceOffset, CaretAffinity affinity, bool moveRight) {
        if (Lines.IsEmpty)
            return (0, CaretAffinity.Leading);
        int displayOffset = paragraph.ToDisplay(sourceOffset);
        TextCaret current = CaretAtDisplay(displayOffset, affinity);
        List<(int Offset, CaretAffinity Affinity, float X)> stops = VisualStops(current.Line);
        int at = stops.FindIndex(stop => stop.Offset == displayOffset && stop.Affinity == affinity) switch {
            < 0 => Enumerable.Range(0, stops.Count).MinBy(index => float.Abs(stops[index].X - current.Primary.Left)),
            var exact => exact,
        };
        int delta = moveRight ? 1 : -1;
        return FindNext(stops, at + delta, current.Primary.Left).IfNone(() => {
            int lineStep = paragraph.DirectionAt(Lines[current.Line].Start) is TextDirection.RightToLeft ? -delta : delta;
            int nextLine = current.Line + lineStep;
            if (nextLine < 0 || nextLine >= Lines.Count)
                return (sourceOffset, affinity);
            List<(int Offset, CaretAffinity Affinity, float X)> neighbor = VisualStops(nextLine);
            int entry = moveRight ? 0 : neighbor.Count - 1;
            return FindNext(neighbor, entry, sameLineX: null).IfNone((sourceOffset, affinity));
        });

        Option<(int Offset, CaretAffinity Affinity)> FindNext(List<(int Offset, CaretAffinity Affinity, float X)> list, int start, float? sameLineX) {
            for (int index = start; index >= 0 && index < list.Count; index += delta)
                if (list[index] is var stop && paragraph.ToSource(stop.Offset) is var mapped
                    && (mapped != sourceOffset || (stop.Affinity != affinity && stop.X != sameLineX)))
                    return (mapped, stop.Affinity);
            return None;
        }
    }

    private List<(int Offset, CaretAffinity Affinity, float X)> VisualStops(int lineIndex) {
        Line line = Lines[lineIndex];
        ReadOnlySpan<int> boundaries = paragraph.DisplayBoundaries;
        int contentEnd = line.ContentEnd(paragraph.DisplayText);
        bool lineRtl = paragraph.DirectionAt(line.Start) is TextDirection.RightToLeft;
        List<(int Offset, CaretAffinity Affinity, float X)> stops = [];
        bool prevRtl = lineRtl;
        foreach ((Run run, float x) in line.Runs.AsEnumerable().Where(static held => held.Run.Kind is not RunKind.Ellipsis).OrderBy(static held => held.X)) {
            int limit = int.Min(run.End, contentEnd);
            if (run.Start >= limit)
                continue;
            bool runRtl = run.Direction is TextDirection.RightToLeft;
            int first = boundaries.UpperBound(run.Start - 1);
            int last = boundaries.UpperBound(limit) - 1;
            for (int step = 0; step <= last - first; step++) {
                int offset = boundaries[runRtl ? last - step : first + step];
                CaretAffinity affinity = offset == limit ? CaretAffinity.Trailing : CaretAffinity.Leading;
                (int Offset, CaretAffinity Affinity, float X) candidate = (offset, affinity, x + run.Caret(offset));
                if (step is 0 && stops.Count > 0 && stops[^1].X == candidate.X) {
                    if (prevRtl == runRtl ? stops[^1].Offset == offset && affinity is CaretAffinity.Leading : prevRtl != lineRtl && runRtl == lineRtl)
                        stops[^1] = candidate;
                } else
                    stops.Add(candidate);
            }

            prevRtl = runRtl;
        }

        if (stops.Count is 0)
            stops.Add((line.Start, CaretAffinity.Leading, CaretAtDisplay(line.Start, CaretAffinity.Leading).Primary.Left));
        return stops;
    }
}
