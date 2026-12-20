using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using Meziantou.Framework;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Layout;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.Presentation.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Passage(Shaping Shaping, CultureInfo Culture, TextStyle Style, Seq<(string Text, TextStyle Style)> Faces, TextAlignment Alignment, Option<int> MaxLines,
    Option<float> MaxHeight, Fraction Truncation);

internal sealed record CaretGeometry(SKRect Primary, Option<SKRect> Secondary, int Line, bool IsRtl, float Baseline);

internal readonly record struct TextHit(int Offset, bool Trailing, CaretAffinity Affinity, int Line, int OverLine, int OverOffset, bool IsInside) {
    internal static TextHit Empty { get; } = new(0, Trailing: false, CaretAffinity.Leading, 0, -1, -1, IsInside: false);
}

internal sealed class TextSource {
    private readonly Lazy<Seq<int>> _words;
    private readonly Lazy<Seq<int>> _graphemes;
    private readonly Seq<(int Start, int Length, TextStyle Style)> _styles;

    internal TextSource(string text, TextDirection baseDirection, Shaping shaping, CultureInfo culture, Seq<(int Start, int Length, TextStyle Style)> styles) {
        (Text, BaseDirection, _styles) = (text, baseDirection, styles);
        _words = new(() => text.Length is 0 ? [] : shaping.WordBreaks(text, culture));
        _graphemes = new(() => text.Length is 0 ? [] : Shaping.GraphemeBreaks(text));
    }

    internal string Text { get; }
    internal TextDirection BaseDirection { get; }
    internal int Length => Text.Length;
    internal Seq<int> WordBoundaries => _words.Value;
    internal Seq<int> GraphemeBoundaries => _graphemes.Value;

    internal Option<TextStyle> StyleAt(int utf16Index)
        => _styles.Find(run => utf16Index >= run.Start && utf16Index < run.Start + run.Length)
            .Map(static run => run.Style);

    public override string ToString() => Text;
}

internal sealed class Typeset(Paragraph paragraph, float width, Seq<Typeset.Line> lines, bool truncated) {
    private Lazy<SKRect> BoundsCache => field ??= new(() => Typesetting.Bounds(Glyphs));
    private readonly Lazy<Seq<(Run Run, SKPoint Origin)>> _glyphs = new(() => Typesetting.GlyphRuns(lines).Strict());
    private Lazy<Seq<(Run Run, SKPoint[] Offsets, float Outset)>> PathCache
        => field ??= new(() => Typesetting.PathRuns(Glyphs, lines));
    private readonly Lazy<int[]> _lineEnds = new(() => [.. lines.Map(static line => line.End)]);
    private readonly Lazy<float[]> _lineBottoms = new(() => [.. lines.Map(static line => line.Y + line.Metrics.Height)]);

    internal Paragraph Paragraph => paragraph;
    internal TextSource Source => paragraph.Source;
    internal float Width => width;
    internal Seq<Line> Lines => lines;
    internal Seq<(Run Run, SKPoint Origin)> Glyphs => _glyphs.Value;
    internal Seq<(Run Run, SKPoint[] Offsets, float Outset)> PathRuns => PathCache.Value;
    internal float PathOutset => PathRuns.Map(static held => held.Outset).Max(0f);
    internal bool Truncated => truncated;
    internal SKSize Size { get; } = new(lines.Map(static line => line.Width).Max(0f), lines.Last.Map(static line => line.Y + line.Metrics.Height).IfNone(0f));
    internal SKRect InkBounds => BoundsCache.Value;
    internal Map<int, Seq<((int Start, int End) Range, SKRect Bounds)>> Parts { get; } = toMap(
        (from line in lines.AsEnumerable()
         from held in line.Runs.AsEnumerable()
         where held.Run.Kind is RunKind.Normal
         from head in held.Run.Style.Part.ToSeq().AsEnumerable()
         select (Head: head, Laid: ((held.Run.Start, held.Run.End), Bounds: SKRect.Create(held.X, line.Y, held.Run.Width, line.Metrics.Height))))
        .GroupBy(static run => run.Head, static run => run.Laid)
        .Select(static part => (part.Key, toSeq(part).Strict())));

    internal SKRect Overhang
        => new(float.Max(0f, -InkBounds.Left), float.Max(0f, -InkBounds.Top),
            float.Max(0f, InkBounds.Right - Size.Width), float.Max(0f, InkBounds.Bottom - Size.Height));

    internal Option<float> At(Baseline baseline)
        => Lines.At(baseline.Line.GetOffset(Lines.Count)).Map(line => line.Y + line.Metrics.Baseline
            - paragraph.CapHeight * (float)baseline.Rise);

    internal Option<int> PartAt(SKPoint local)
        => Parts.IsEmpty
            ? None
            : HitTest(local).OverOffset switch {
                >= 0 and var over => Source.StyleAt(over).Bind(static style => style.Part),
                _ => None,
            };

    internal CaretGeometry CaretAt(int index, CaretAffinity affinity = CaretAffinity.Leading) {
        int offset = int.Clamp(index, 0, Source.Length);
        float box = float.IsFinite(width) ? width : Size.Width;
        return Lines.IsEmpty
            ? new CaretGeometry(SKRect.Create(Paragraph.Lean * box, 0f, 0f, Paragraph.EmptyLineMetrics.Height), None, 0,
                Source.BaseDirection is TextDirection.RTL, Paragraph.EmptyLineMetrics.Baseline)
            : OnLine(System.Array.BinarySearch(_lineEnds.Value, offset) switch {
                < 0 and var after => int.Min(~after, Lines.Count - 1),
                var exact when affinity is CaretAffinity.Trailing && !Lines[exact].HardBreak => exact,
                var exact => int.Min(exact + 1, Lines.Count - 1),
            });

        CaretGeometry OnLine(int lineIndex) {
            Line line = Lines[lineIndex];
            Option<(float X, bool Rtl)> leading = line.Runs.Find(held => held.Run.Kind is not RunKind.Ellipsis && offset >= held.Run.Start && offset < held.Run.End)
                .Map(AnchorOf);
            Option<(float X, bool Rtl)> trailing = line.Runs.Find(held => held.Run.Kind is not RunKind.Ellipsis && offset == held.Run.End)
                .Map(AnchorOf);
            (Option<(float X, bool Rtl)> primary, Option<(float X, bool Rtl)> alternate) = affinity switch {
                CaretAffinity.Leading => (leading | trailing, trailing),
                CaretAffinity.Trailing => (trailing | leading, leading),
            };
            (float x, bool rtl) = primary.IfNone(() => (Paragraph.LeanAt(line.Start) * (box - line.Width), Paragraph.DirectionAt(line.Start) is TextDirection.RTL));
            Option<SKRect> secondary = alternate.Filter(edge => edge.Rtl != rtl && edge.X != x).Map(edge => Frame(edge.X));
            return new CaretGeometry(Frame(x), secondary, lineIndex, rtl, line.Y + line.Metrics.Baseline);

            SKRect Frame(float at) => SKRect.Create(at, line.Y, 0f, line.Metrics.Height);
        }

        (float X, bool Rtl) AnchorOf((Run Run, float X) held)
            => (held.X + held.Run.Caret(offset), held.Run.Direction is TextDirection.RTL);
    }

    internal Seq<SKRect> SelectionRects(int start, int end) {
        int lo = int.Clamp(int.Min(start, end), 0, Source.Length);
        int hi = int.Clamp(int.Max(start, end), 0, Source.Length);
        return lo >= hi ? [] : Lines.Filter(line => line.Start < hi && lo < line.End).Bind(Selected);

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
                    None: () => rects.Add(new SKRect(segment.Left, line.Y, segment.Right, line.Y + line.Metrics.Height))));
        }
    }

    internal SKRect FirstVisualLineBounds(int start, int end) {
        Seq<SKRect> selected = SelectionRects(start, end);
        return selected.Head.Map(first => selected.TakeWhile(rect => rect.Top.CompareTo(first.Top) is 0).Fold(first, SKRect.Union))
            .IfNone(() => CaretAt(int.Min(start, end), CaretAffinity.Leading).Primary);
    }

    internal TextHit HitTest(SKPoint at) {
        return Lines.IsEmpty
            ? TextHit.Empty
            : Hit(int.Min(System.Array.BinarySearch(_lineBottoms.Value, at.Y) switch { < 0 and var after => ~after, var exact => exact + 1 }, Lines.Count - 1));

        TextHit Hit(int index) {
            Line line = Lines[index];
            bool inside = at.Y >= line.Y && at.Y < line.Y + line.Metrics.Height;
            TextHit hit = line.HitTest(at.X, Source.Text);
            return hit with {
                Line = index,
                OverLine = inside ? index : -1,
                OverOffset = inside ? hit.OverOffset : -1,
                IsInside = inside && hit.OverOffset >= 0,
            };
        }
    }

    internal sealed record Run(int Start, int Length, TextStyle Style, SKTypeface Typeface, byte BidiLevel,
        ReadOnlyMemory<ushort> Glyphs, ReadOnlyMemory<SKPoint> Positions, ReadOnlyMemory<float> Advances, ReadOnlyMemory<int> Clusters, ReadOnlyMemory<float> Carets,
        ReadOnlyMemory<int> Graphemes, ReadOnlyMemory<int> Unsafe, SKFontMetrics Metrics, float Em = 1f, float Rise = 0f, RunKind Kind = RunKind.Normal) {
        private static readonly Comparer<int> s_descending = Comparer<int>.Create(static (first, second) => second.CompareTo(first));
        private Comparer<int> Order => Direction is TextDirection.RTL ? s_descending : Comparer<int>.Default;
        internal TextDirection Direction => Bidi.Direction(BidiLevel);
        internal int End => Start + Length;
        internal float Width => Advance(Start, End);
        internal float Origin => Direction is TextDirection.RTL ? Carets.Span[^1] : Carets.Span[0];
        internal float FontSize => Style.FontSize * Em;
        internal float Leading => ((Metrics.Descent - Metrics.Ascent) * (Style.LineHeight - 1f) + Metrics.Leading) / 2f;
        internal Seq<int> Stops => toSeq(MemoryMarshal.ToEnumerable(Clusters).Append(Start).Append(End).Distinct().Order());

        public bool Equals([NotNullWhen(true)] Run? other)
            => other is not null && Equals(Typeface, other.Typeface) && FontSize.CompareTo(other.FontSize) is 0 && Glyphs.Equals(other.Glyphs) && Positions.Equals(other.Positions);

        public override int GetHashCode() => HashCode.Combine(Typeface, FontSize, Glyphs, Positions);

        internal float Caret(int index) => Carets.Span[int.Clamp(index - Start, 0, Length)] - Origin;

        internal float Advance(int first, int last) {
            int lo = int.Clamp(first - Start, 0, Length);
            int hi = int.Clamp(last - Start, 0, Length);
            return Direction is TextDirection.RTL ? Carets.Span[lo] - Carets.Span[hi] : Carets.Span[hi] - Carets.Span[lo];
        }

        internal bool Cuts(int point)
            => point == Start || point == End || (Clusters.Span.BinarySearch(point, Order) >= 0 && Unsafe.Span.BinarySearch(point, Order) < 0);

        internal Run Slice(int start, int end, RunKind kind) {
            bool full = start == Start && end == End;
            System.Range glyphs = full ? System.Range.All : Direction is TextDirection.RTL ? Bound(end)..Bound(start) : Bound(start)..Bound(end);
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
                    (var index, TextDirection.RTL) => Clusters.Span[index..].IndexOfAnyExcept(point) switch { < 0 => Clusters.Length, var after => index + after },
                    (var index, _) => Clusters.Span[..index].LastIndexOfAnyExcept(point) + 1,
                };
        }
    }

    internal sealed record Line(Seq<(Run Run, float X)> Runs, int Start, int End, float Y, float Width, (float Baseline, float Height) Metrics, bool HardBreak = false) {
        internal TextHit HitTest(float x, string text)
            => (Over(x, text) | Beside(x)).Map(hit => {
                int point = HardBreak && hit.Index >= End
                    ? Enumerable.Range(Start, End - Start).Reverse().TakeWhile(index => Paragraph.IsHardBreakChar(text, index)).DefaultIfEmpty(End).Last()
                    : hit.Index;
                CaretAffinity affinity = hit.Trailing || (point == End && !HardBreak) ? CaretAffinity.Trailing : CaretAffinity.Leading;
                return new TextHit(point, hit.Trailing, affinity, 0, hit.Over >= 0 ? 0 : -1, hit.Over, hit.Over >= 0);
            }).IfNone(new TextHit(Start, Trailing: false, CaretAffinity.Leading, 0, -1, -1, IsInside: false));

        private Option<(int Index, int Over, bool Trailing)> Over(float x, string text)
            => from held in Runs.Find(held => held.Run.Kind is not RunKind.Ellipsis && x >= held.X && x < held.X + held.Run.Width)
               let stops = MemoryMarshal.ToEnumerable(held.Run.Graphemes).Where(point => point > held.Run.Start && point < held.Run.End)
                   .Prepend(held.Run.Start).Append(held.Run.End)
               from cluster in toSeq(stops
                   .Window(2, pair => (Start: pair[0], End: pair[1], X1: held.X + held.Run.Caret(pair[0]), X2: held.X + held.Run.Caret(pair[1]))))
                   .Find(cluster => x >= float.Min(cluster.X1, cluster.X2) && x < float.Max(cluster.X1, cluster.X2))
               let leads = (x < float.Lerp(cluster.X1, cluster.X2, 0.5f)) == (held.Run.Direction is TextDirection.LTR)
               let isBreak = cluster.Start < text.Length && Paragraph.IsHardBreakChar(text, cluster.Start)
               select leads || isBreak ? (cluster.Start, cluster.Start, false) : (cluster.End, cluster.Start, true);

        private Option<(int Index, int Over, bool Trailing)> Beside(float x)
            => Runs.AsEnumerable().Where(static held => held.Run.Kind is not RunKind.Ellipsis)
                .Select(held => {
                    bool before = (x < held.X) == (held.Run.Direction is TextDirection.LTR);
                    return (Index: before ? held.Run.Start : held.Run.End, X: x < held.X ? held.X : held.X + held.Run.Width, Trailing: !before);
                })

                .OrderBy(edge => float.Abs(edge.X - x))
                .Select(static edge => Some((edge.Index, -1, edge.Trailing))).FirstOrDefault();

        internal static (float Baseline, float Height) Measure(IEnumerable<Run> runs, (float Baseline, float Height) fallback)
            => runs.Aggregate(fallback, static (size, run) => {
                float baseline = float.MaxNumber(size.Baseline, run.Leading - run.Metrics.Ascent + run.Rise);
                float descent = float.MaxNumber(size.Height - size.Baseline, run.Leading + run.Metrics.Descent - run.Rise);
                return (baseline, baseline + descent);
            });
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Paragraph {

    // --- [STATE]

    private readonly string _text;
    private readonly Bidi.Result _bidi;
    private readonly Typeset.Run[] _runs;
    private readonly int[] _ends;
    private readonly Lazy<(int[] Ends, int[] Measures, int[] Limits, float[] Reaches)> _breaks;
    private readonly Lazy<float[]> _reach;
    private readonly Lazy<Typeset.Run> _mark;
    private readonly Lazy<float> _minContent;
    private readonly Lazy<Typeset> _natural;
    private readonly Seq<Chunk> _unbroken;
    private const string Ellipsis = "…";

    internal Paragraph(Passage passage) {
        (Passage, Shaping shaping) = (passage, passage.Shaping);
        Seq<(int Start, int Length, TextStyle Style)> styleRuns = passage.Faces
            .Filter(static face => face.Text.Length > 0)
            .Offsets(0, static (offset, face) => offset + face.Text.Length, static (face, start) => (start, face.Text.Length, face.Style))
            .Strict();
        _text = string.Concat(passage.Faces.Map(static face => face.Text));
        _bidi = Bidi.Resolve(_text, passage.Style.TextDirection, passage.Culture, styleRuns);
        Source = new TextSource(_text, _bidi.BaseDirection, shaping, passage.Culture, styleRuns);
        (EmptyLineMetrics, CapHeight) = PrimaryMetrics(shaping, passage.Style);
        _runs = [.. Typesetting.Itemize(shaping, _text, styleRuns, _bidi, passage.Culture)
            .Select(run => Typesetting.Shaped(shaping, _text, run.Start, run.Start, run.Length, run.Style, run.Typeface, run.Level, passage.Culture))];
        _ends = System.Array.ConvertAll(_runs, static run => run.End);
        _reach = new(() => [.. toSeq(_runs).Offsets(0f, static (reach, run) => reach + run.Width, static (run, reach) =>
            Enumerable.Range(run.Start, run.Length).Select(point => reach + run.Advance(run.Start, point))).SelectMany(identity),
            _runs.Sum(static run => run.Width)]);
        _breaks = new(Breaks);
        _mark = new(Mark);
        _minContent = new(() => SingleLine ? float.Min(Natural.Size.Width, _mark.Value.Width)
            : _breaks.Value.Ends.Prepend(0).Zip(_breaks.Value.Measures, (first, measure) => Ranged(first, measure, measure).Width).DefaultIfEmpty().Max());
        _unbroken = _text.Length is 0 ? []
            : HasHardBreak(_text) ? Wrapped(float.PositiveInfinity)
            : [Ranged(0, _text.Length, Measured(_text.Length, 0))];
        _natural = new(() => At(float.PositiveInfinity));
    }

    internal Passage Passage { get; }
    internal TextSource Source { get; }
    internal (float Baseline, float Height) EmptyLineMetrics { get; }
    internal float CapHeight { get; }
    internal Typeset Natural => _natural.Value;
    internal float MinContent => _minContent.Value;
    internal float Lean => LeanAt(0);
    internal float LeanAt(int offset) => Typesetting.Alignment(Passage.Alignment, DirectionAt(offset));
    internal TextDirection DirectionAt(int offset) => Bidi.Direction(_bidi.LevelAt(offset));
    private bool SingleLine => Passage.MaxLines.Exists(static max => max is 1);

    private static ((float Baseline, float Height) Size, float CapHeight) PrimaryMetrics(Shaping shaping, TextStyle style) {
        SKTypeface face = shaping.Instance(shaping.Typeface(style), style);
        using SKFont font = new(face, style.FontSize) { LinearMetrics = true, Subpixel = true };
        SKFontMetrics metrics = font.Metrics;
        float leading = ((metrics.Descent - metrics.Ascent) * (style.LineHeight - 1f) + metrics.Leading) / 2f;
        float baseline = float.Max(0f, leading - metrics.Ascent);
        float descent = float.Max(0f, leading + metrics.Descent);
        return ((baseline, float.Max(style.FontSize, baseline + descent)), metrics.CapHeight);
    }

    // --- [LINES]

    private sealed record Chunk(int Start, int End, Seq<Typeset.Run> Runs, (float Baseline, float Height) FallbackMetrics, bool HardBreak = false) {
        internal float Width { get; } = Typesetting.Width(Runs);
        internal (float Baseline, float Height) Metrics { get; } = Typeset.Line.Measure(Runs, FallbackMetrics);
    }

    internal Typeset At(float width) {
        float available = float.IsFinite(width) ? float.Max(0f, width) : float.PositiveInfinity;
        int most = Passage.MaxLines.IfNone(int.MaxValue);
        Seq<Chunk> flowed = (_unbroken.Take(most).ForAll(chunk => chunk.Width <= available) ? _unbroken : Wrapped(available)).Take(most);
        Seq<Chunk> withTrailing = flowed.Count < most && flowed.Last.Exists(last => last.End == Source.Length && last.HardBreak)
            ? flowed.Add(new Chunk(Source.Length, Source.Length, [], EmptyLineMetrics))
            : flowed;
        Seq<Chunk> chunks = Passage.MaxHeight.Map(max => withTrailing.Offsets(0f, static (top, chunk) => top
            + chunk.Metrics.Height, static (chunk, top) => (Chunk: chunk, Bottom: top + chunk.Metrics.Height))
            .TakeWhile(held => held.Bottom <= max).Map(static held => held.Chunk)).IfNone(withTrailing).Strict();
        bool clipped = chunks.Last.Map(static chunk => chunk.End).IfNone(0) < Source.Length || (SingleLine && chunks.Exists(chunk => chunk.Width > available));
        Seq<Chunk> plans = clipped ? Elided(chunks, available) : chunks;
        float box = float.IsFinite(available) ? available : plans.Map(static plan => plan.Width).DefaultIfEmpty().Max();
        Seq<Typeset.Line> lines = plans.Offsets(0f, static (top, plan) => top + plan.Metrics.Height, (plan, top) => Positioned(plan, top, box)).Strict();
        return new Typeset(this, width, lines, clipped || plans.Exists(plan => plan.Width > available));
    }

    private Seq<Chunk> Wrapped(float available)
        => toSeq(SuperEnumerable.Generate(Broken(0, available), chunk => Broken(chunk.End, available)).TakeUntil(chunk => chunk.End >= Source.Length));

    private Chunk Broken(int first, float available) {
        (int[] ends, int[] measures, int[] limits, float[] reaches) = _breaks.Value;
        float space = _reach.Value[first] + available + Passage.Style.FontSize;
        int nearest = Past(ends, first);
        int farthest = int.Clamp(Past(reaches, space) - 1, nearest, limits[nearest]);
        Seq<int> stops = toSeq(Source.GraphemeBoundaries.SkipWhile(stop => stop <= first).TakeWhile(stop => stop <= ends[nearest]));
        return (toSeq(Enumerable.Range(nearest, farthest - nearest + 1).Reverse()).Map(index => Ranged(first, ends[index], measures[index])).Find(chunk => chunk.Width <= available)
                || toSeq(stops.TakeWhile(stop => _reach.Value[stop] <= space)).Rev().Map(stop => Ranged(first, stop, stop)).Find(chunk => chunk.Width <= available)
                || stops.Head.Map(stop => Ranged(first, stop, stop)))
            .IfNone(() => Ranged(first, ends[nearest], ends[nearest]));
    }

    private Typeset.Line Positioned(Chunk plan, float top, float box) {
        bool rtl = DirectionAt(plan.Start) is TextDirection.RTL;
        Seq<(int Order, Typeset.Run Run)> ordered = plan.Runs.Map(static (run, order) => (Order: order, Run: run)).Strict();
        Seq<(int Order, Typeset.Run Run)> hanging = ordered.Filter(static held => held.Run.Kind is RunKind.TrailingWhitespace).Strict();
        Seq<(int Order, Typeset.Run Run)> content = ordered.Filter(static held => held.Run.Kind is not RunKind.TrailingWhitespace).Strict();
        Seq<(int Order, Typeset.Run Run)> placed = Bidi.VisualOrder(content, static held => held.Run.BidiLevel);
        float origin = LeanAt(plan.Start) * (box - plan.Width) - (rtl ? hanging.Sum(static held => held.Run.Width) : 0f);
        Seq<(int Order, Typeset.Run Run)> visual = rtl ? hanging.Rev() + placed : placed + hanging;
        return new Typeset.Line(toSeq(visual
                .Offsets(origin, static (left, held) => left + held.Run.Width, static (held, left) => (held.Order, held.Run, X: left))
                .OrderBy(static held => held.Order)
                .Select(static held => (held.Run, held.X))).Strict(),
            plan.Start, plan.End, top, plan.Width, plan.Metrics, plan.HardBreak);
    }

    // --- [BREAKS]

    private (int[] Ends, int[] Measures, int[] Limits, float[] Reaches) Breaks() {
        int[] ends = [.. Passage.Shaping.LineBreaks(_text, Passage.Culture).Skip(1)];
        int[] measures = [.. ends.Prepend(0).Zip(ends, (floor, end) => Measured(end, floor))];
        return (ends, measures,
            [.. Enumerable.Range(0, ends.Length).ScanRight((index, limit) => EndsWithHardBreak(ends[index]) ? index : limit)],
            System.Array.ConvertAll(measures, measure => _reach.Value[measure]));
    }

    private bool EndsWithHardBreak(int end) => end > 0 && IsHardBreakChar(_text, end - 1);

    private static bool HasHardBreak(string text) => Enumerable.Range(0, text.Length).Any(index => IsHardBreakChar(text, index));

    internal static bool IsHardBreakChar(string text, int index)
        => UnicodeProperties.GetLineBreakClass(text[index]) is UnicodeLineBreakClass.MandatoryBreak
            or UnicodeLineBreakClass.CarriageReturn or UnicodeLineBreakClass.LineFeed or UnicodeLineBreakClass.NextLine;

    private static int Past<T>(T[] sorted, T sought) where T : IComparisonOperators<T, T, bool>
        => ~System.Array.BinarySearch(sorted, sought, Comparer<T>.Create(static (held, bound) => held <= bound ? -1 : 1));

    private IEnumerable<Typeset.Run> Runs(int first, int last)
        => _runs.Skip(Past(_ends, first)).TakeWhile(run => run.Start < last);

    private int Measured(int end, int floor)
        => end - Enumerable.Range(floor, end - floor).Reverse()
            .TakeWhile(index => UnicodeProperties.GetLineBreakClass(_text[index]) is UnicodeLineBreakClass.Space || IsHardBreakChar(_text, index)).Count();

    private Chunk Ranged(int first, int last, int measure) {
        byte[] lineLevels = _bidi.LineLevels(first, last);
        bool hyphenated = first < last && last < Source.Length && _text[last - 1] is '\u00ad';
        string lineText = hyphenated ? $"{_text.AsSpan(first, last - first - 1)}-" : _text[first..last];
        Seq<Typeset.Run> built = toSeq(
            from run in Runs(first, last)
            let start = int.Max(first, run.Start)
            let stop = int.Min(last, run.End)
            let cut = int.Clamp(measure, start, stop)
            from piece in new[] { (Start: start, End: cut, Kind: RunKind.Normal), (Start: cut, End: stop, Kind: RunKind.TrailingWhitespace) }
            where piece.Start < piece.End
            from segment in Enumerable.Range(piece.Start, piece.End - piece.Start).GroupAdjacent(index => lineLevels[index - first])
            let begin = segment.First()
            let end = begin + segment.Count()
            select !(hyphenated && end == last) && segment.Key == run.BidiLevel && run.Cuts(begin) && run.Cuts(end)
                ? run.Slice(begin, end, piece.Kind)
                : Typesetting.Shaped(Passage.Shaping, lineText, begin - first, begin, end - begin, run.Style, run.Typeface, segment.Key, Passage.Culture, piece.Kind)).Strict();
        return new Chunk(first, last, built, EmptyLineMetrics, EndsWithHardBreak(last));
    }

    // --- [ELISION]

    private Typeset.Run Mark() {
        TextStyle plain = Passage.Style with { Variant = None, ReplacementCharacter = '\0' };
        Bidi.Result ellipsisBidi = Bidi.Resolve(Ellipsis, Source.BaseDirection, Passage.Culture);
        return Typesetting.Itemize(Passage.Shaping, Ellipsis, [(0, Ellipsis.Length, plain)], ellipsisBidi, Passage.Culture).Head
            .Map(item => Typesetting.Shaped(Passage.Shaping, Ellipsis, 0, 0, Ellipsis.Length, item.Style, item.Typeface, _bidi.BaseLevel, Passage.Culture, RunKind.Ellipsis))
            .IfNone(() => Typesetting.Shaped(Passage.Shaping, Ellipsis, 0, 0, Ellipsis.Length, plain, Passage.Shaping.Instance(Passage.Shaping.Typeface(plain), plain),
                _bidi.BaseLevel, Passage.Culture, RunKind.Ellipsis));
    }

    private Seq<Chunk> Elided(Seq<Chunk> chunks, float available)
        => toSeq(Enumerable.Range(1, chunks.Count).Reverse())
            .Map(count => (Kept: chunks.Take(count - 1), Last: Elided(chunks[count - 1], available)))
            .Find(held => Passage.MaxHeight.ForAll(max => held.Last.Metrics.Height + held.Kept.Sum(static chunk => chunk.Metrics.Height) <= max))
            .Map(static held => held.Kept.Add(held.Last).Strict()).IfNone([]);

    private Chunk Elided(Chunk chunk, float available) {
        int end = SingleLine && _breaks.Value.Ends.Length > 0 ? _breaks.Value.Ends[_breaks.Value.Limits[0]] : chunk.End;
        Seq<Typeset.Run> entries = Ranged(chunk.Start, end, Measured(end, chunk.Start)).Runs.Filter(static run => run.Kind is not RunKind.TrailingWhitespace).Strict();
        Typeset.Run marker = _mark.Value with { BidiLevel = _bidi.LevelAt(chunk.Start) };
        float budget = available - marker.Width;
        float headBudget = SingleLine ? budget * (float)Passage.Truncation : budget;
        (int At, float Prefix)[] stops = [.. entries.Offsets(0f, static (sum, run) => sum + run.Width,
            static (run, reach) => run.Stops.Map(stop => (At: stop, Prefix: reach + run.Advance(run.Start, stop)))).AsEnumerable()
            .SelectMany(static runStops => runStops.AsEnumerable()).Prepend((At: chunk.Start, Prefix: 0f)).DistinctBy(static stop => stop.At)];
        float[] widths = System.Array.ConvertAll(stops, static stop => stop.Prefix);
        int head = int.Max(0, Past(widths, headBudget) - 1);
        int tail = int.Clamp(System.Array.BinarySearch(widths, widths[^1] - (budget - widths[head])) switch {
            < 0 and var after => ~after,
            var exact => exact,
        }, head, widths.Length - 1);
        Seq<Typeset.Run> runs = budget >= 0f
            ? toSeq(SuperEnumerable.Generate((Head: head, Tail: tail), Shrink).TakeWhile(static cut => cut.Head <= cut.Tail)
                .Select(cut => Joined(Prefix(stops[cut.Head].At).Add(marker) + Suffix(stops[cut.Tail].At), DirectionAt(chunk.Start))))
                .Find(runs => Typesetting.Width(runs) <= available).IfNone([marker])
            : [];
        return new Chunk(chunk.Start, end, runs, EmptyLineMetrics);

        Seq<Typeset.Run> Prefix(int offset)
            => toSeq(entries.TakeWhile(run => run.Start < offset).Select(run => run.Slice(run.Start, int.Min(offset, run.End), run.Kind)));
        Seq<Typeset.Run> Suffix(int offset)
            => toSeq(entries.SkipWhile(run => run.End <= offset).Select(run => run.Slice(int.Max(offset, run.Start), run.End, run.Kind)));
        (int Head, int Tail) Shrink((int Head, int Tail) cut)
            => (cut.Head, cut.Tail) switch {
                ( > 0, _) when cut.Tail == widths.Length - 1 || widths[cut.Head] >= widths[^1] - widths[cut.Tail] => (cut.Head - 1, cut.Tail),
                (_, _) when cut.Tail < widths.Length - 1 => (cut.Head, cut.Tail + 1),
                _ => (1, 0),
            };
    }

    private Seq<Typeset.Run> Joined(Seq<Typeset.Run> parts, TextDirection direction) {
        Seq<(Typeset.Run Run, string Slice, int Offset)> pieces = parts
            .Offsets(0, static (offset, run) => offset + run.Length, (run, offset) => (
                Run: run,
                Slice: run.Kind is RunKind.Ellipsis ? Ellipsis : _text[run.Start..(run.Start + run.Length)],
                Offset: offset))
            .Strict();
        string displayed = string.Concat(pieces.Map(static held => held.Slice));
        Bidi.Result displayBidi = Bidi.Resolve(displayed, direction, Passage.Culture,
            pieces.Map(static piece => (piece.Offset, piece.Slice.Length, piece.Run.Style)));
        return toSeq(from piece in pieces
                     from item in Enumerable.Range(piece.Offset, piece.Slice.Length).GroupAdjacent(at => displayBidi.Levels[at])
                     let begin = item.First()
                     let originalStart = piece.Run.Kind is RunKind.Ellipsis ? 0 : piece.Run.Start + (begin - piece.Offset)
                     select Typesetting.Shaped(Passage.Shaping, displayed, begin, originalStart, item.Count(),
                         piece.Run.Style, piece.Run.Typeface, item.Key, Passage.Culture, piece.Run.Kind)).Strict();
    }
}
