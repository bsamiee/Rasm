using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using ICU4N;
using ICU4N.Globalization;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;
using Topten.RichTextKit.Utils;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Passage(Shaping Shaping, CultureInfo Culture, TextStyle Style, Seq<(string Text, TextStyle Style)> Faces, TextAlignment Alignment, Option<int> MaxLines,
    Option<float> MaxHeight, Fraction Truncation);

internal sealed class Typeset(Paragraph paragraph, float width, Seq<Typeset.Line> lines, bool truncated) {
    private readonly Lazy<SKRect> _bounds = new(() => Typesetting.Bounds(paragraph, lines));
    private readonly Lazy<Seq<(Run Run, SKPoint Origin)>> _glyphs = new(() => Typesetting.GlyphRuns(paragraph, lines).Strict());
    private readonly Lazy<Seq<(Run Run, float Start, float[] Advances, SKPoint[] Offsets, float Outset)>> _pathRuns
        = new(() => Typesetting.PathRuns(paragraph, lines));

    internal Paragraph Paragraph => paragraph;
    internal TextBlock Source => paragraph.Source;
    internal float Width => width;
    internal Seq<Line> Lines => lines;
    internal Seq<(Run Run, SKPoint Origin)> Glyphs => _glyphs.Value;
    internal Seq<(Run Run, float Start, float[] Advances, SKPoint[] Offsets, float Outset)> PathRuns => _pathRuns.Value;
    internal float PathOutset => PathRuns.Map(static held => held.Outset).Max(0f);
    internal bool Truncated => truncated;
    internal SKSize Size { get; } = new(lines.Map(static line => line.Width).Max(0f), lines.Last.Map(static line => line.Y + line.Metrics.Height).IfNone(0f));
    internal SKRect InkBounds => _bounds.Value;
    internal Map<int, Seq<(Slice<int> Text, SKRect Bounds)>> Parts { get; } = toMap(
        (from line in lines.AsEnumerable()
         from held in line.Runs.AsEnumerable()
         where held.Run.Kind is FontRunKind.Normal
         from head in held.Run.Style.Part.ToSeq().AsEnumerable()
         select (Head: head, Laid: (held.Run.Text, Bounds: SKRect.Create(held.X, line.Y, held.Run.Width, line.Metrics.Height))))
        .GroupBy(static run => run.Head, static run => run.Laid)
        .Select(static part => (part.Key, toSeq(part).Strict())));

    internal SKRect Overhang
        => new(float.Max(0f, -InkBounds.Left), float.Max(0f, -InkBounds.Top),
            float.Max(0f, InkBounds.Right - Size.Width), float.Max(0f, InkBounds.Bottom - Size.Height));

    internal Option<float> At(Baseline baseline)
        => Lines.At(baseline.Line.GetOffset(Lines.Count)).Map(line => line.Y + line.Metrics.Baseline
            - (baseline.Rise == Fraction.MinValue ? 0f : line.Runs.Map(static held => held.Run.Metrics.CapHeight + held.Run.Rise).Max(0f) * (float)baseline.Rise));

    internal Option<int> PartAt(SKPoint local)
        => Parts.IsEmpty
            ? None
            : HitTest(local).OverCodePointIndex switch {
                >= 0 and var over => ((TextStyle)Source.GetStyleAtOffset(over + 1)).Part,
                _ => None,
            };

    internal SKRect Caret(int index) {
        int point = Source.CharacterToCodePointIndex(index);
        return (Lines.Find(line => point < line.End) || Lines.Last).Map(line => SKRect.Create(
                (line.Runs.Find(held => held.Run.Kind is not FontRunKind.Ellipsis && point >= held.Run.Text.Start && point < held.Run.End)
                    || line.Runs.Find(held => held.Run.Kind is not FontRunKind.Ellipsis && point == held.Run.End))
                .Map(held => held.X + held.Run.Caret(point))
                .IfNone(() => Paragraph.Lean * ((float.IsFinite(width) ? width : Size.Width) - line.Width)),
                line.Y, 0f, line.Metrics.Height))
            .IfNone(SKRect.Empty);
    }

    internal HitTestResult HitTest(SKPoint at)
        => (from row in toSeq(Lines.AsEnumerable().Index().TakeUntil(row => at.Y < row.Item.Y + row.Item.Metrics.Height)).Last
            let line = row.Item
            let over = at.Y >= line.Y && at.Y < line.Y + line.Metrics.Height
            let hit = line.HitTest(at.X)
            select hit with {
                ClosestLine = row.Index,
                OverLine = over ? row.Index : -1,
                OverCodePointIndex = over ? hit.OverCodePointIndex : -1,
            }).IfNone(HitTestResult.None with { ClosestCodePointIndex = 0 });

    internal sealed record Run(Slice<int> Text, TextStyle Style, SKTypeface Typeface, TextDirection Direction, float Visual,
        ReadOnlyMemory<ushort> Glyphs, ReadOnlyMemory<SKPoint> Positions, ReadOnlyMemory<int> Clusters, ReadOnlyMemory<float> Carets,
        ReadOnlyMemory<int> Unsafe, SKFontMetrics Metrics, float Em = 1f, float Rise = 0f, FontRunKind Kind = FontRunKind.Normal) {
        private static readonly Comparer<int> s_descending = Comparer<int>.Create(static (first, second) => second.CompareTo(first));
        private Comparer<int> Order => Direction is TextDirection.RTL ? s_descending : Comparer<int>.Default;
        internal int End => Text.Start + Text.Length;
        internal float Width => Advance(Text.Start, End);
        internal float Origin => Direction is TextDirection.RTL ? Carets.Span[^1] : Carets.Span[0];
        internal float FontSize => Style.FontSize * Em;
        internal float Leading => ((Metrics.Descent - Metrics.Ascent) * (Style.LineHeight - 1f) + Metrics.Leading) / 2f;
        internal Seq<int> Stops => toSeq(MemoryMarshal.ToEnumerable(Clusters).Append(Text.Start).Append(End).Distinct().Order());

        public bool Equals([NotNullWhen(true)] Run? other)
            => other is not null && Equals(Typeface, other.Typeface) && FontSize.CompareTo(other.FontSize) is 0 && Glyphs.Equals(other.Glyphs) && Positions.Equals(other.Positions);

        public override int GetHashCode() => HashCode.Combine(Typeface, FontSize, Glyphs, Positions);

        internal float Caret(int index) => Carets.Span[index - Text.Start] - Origin;

        internal float Advance(int first, int last)
            => Direction is TextDirection.RTL ? Carets.Span[first - Text.Start] - Carets.Span[last - Text.Start] : Carets.Span[last - Text.Start] - Carets.Span[first - Text.Start];

        internal bool Cuts(int point) => point == Text.Start || point == End || (Clusters.Span.BinarySearch(point, Order) >= 0 && Unsafe.Span.BinarySearch(point, Order) < 0);

        internal Run Slice(int start, int end, FontRunKind kind) {
            bool full = start == Text.Start && end == End;
            System.Range glyphs = full ? System.Range.All : Direction is TextDirection.RTL ? Bound(end)..Bound(start) : Bound(start)..Bound(end);
            return full
                ? Kind == kind ? this : this with { Kind = kind }
                : this with {
                    Text = Text.SubSlice(start - Text.Start, end - start),
                    Glyphs = Glyphs[glyphs],
                    Positions = Positions[glyphs],
                    Clusters = Clusters[glyphs],
                    Carets = Carets.Slice(start - Text.Start, end - start + 1),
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

    internal sealed record Line(Seq<(Run Run, float X)> Runs, int End, float Y, float Width, (float Baseline, float Height) Metrics) {
        internal HitTestResult HitTest(float x)
            => Runs switch {
                [.., ( { Kind: FontRunKind.TrailingWhitespace or FontRunKind.Ellipsis, Text: [.., '\n' or 0x2029] } last, var at)]
                    when last.Direction switch { TextDirection.LTR => x >= at + last.Width, _ => x < at }
                    => HitTestResult.None with { ClosestCodePointIndex = last.End - 1 },
                _ => (Over(x) | Beside(x)).Map(hit => new HitTestResult { ClosestCodePointIndex = hit.Index, OverCodePointIndex = hit.Over, AltCaretPosition = hit.Index == End })
                    .IfNone(HitTestResult.None),
            };

        private Option<(int Index, int Over)> Over(float x)
            => from held in Runs.Find(held => held.Run.Kind is not FontRunKind.Ellipsis && x >= held.X && x < held.X + held.Run.Width)
               let stops = held.Run.Stops
               from cluster in toSeq(stops.AsEnumerable()
                   .Window(2, pair => (Start: pair[0], End: pair[1], X1: held.X + held.Run.Caret(pair[0]), X2: held.X + held.Run.Caret(pair[1]))))
                   .Find(cluster => x >= float.Min(cluster.X1, cluster.X2) && x < float.Max(cluster.X1, cluster.X2))
               let leads = (x < float.Lerp(cluster.X1, cluster.X2, 0.5f)) == (held.Run.Direction is TextDirection.LTR)
               select (leads || held.Run.Text[cluster.Start - held.Run.Text.Start] is '\n' ? cluster.Start : cluster.End, cluster.Start);

        private Option<(int Index, int Over)> Beside(float x)
            => Runs.AsEnumerable().Where(static held => held.Run.Kind is not FontRunKind.Ellipsis)
                .Select(held => (Index: (x < held.X) == (held.Run.Direction is TextDirection.LTR)
                    ? held.Run.Text.Start : held.Run.End, X: x < held.X ? held.X : held.X + held.Run.Width))
                .OrderBy(edge => MathF.Abs(edge.X - x)).Select(static edge => Some((edge.Index, -1))).FirstOrDefault();

        internal static (float Baseline, float Height) Measure(IEnumerable<Run> runs)
            => runs.Aggregate(
                (Baseline: 0f, Descent: 0f),
                static (held, run) => (float.MaxNumber(held.Baseline, run.Leading - run.Metrics.Ascent + run.Rise),
                    float.MaxNumber(held.Descent, run.Leading + run.Metrics.Descent - run.Rise)),
                static held => (held.Baseline, held.Baseline + held.Descent));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Paragraph {

    // --- [STATE]

    private readonly Slice<int> _context;
    private readonly Typeset.Run[] _runs;
    private readonly int[] _ends;
    private readonly Lazy<(int[] Ends, int[] Measures, int[] Limits, float[] Reaches)> _breaks;
    private readonly Lazy<float[]> _reach;
    private readonly Lazy<Typeset.Run> _mark;
    private readonly Lazy<float> _minContent;
    private readonly Lazy<Typeset> _natural;
    private readonly Seq<Chunk> _unbroken;

    internal Paragraph(Passage passage) {
        (Passage, Shaping shaping) = (passage, passage.Shaping);
        Source = new TextBlock {
            FontMapper = shaping.Mapper,
            BaseDirection = passage.Style.TextDirection is TextDirection.Auto
                ? passage.Culture.TextInfo.IsRightToLeft ? TextDirection.RTL : TextDirection.LTR
                : passage.Style.TextDirection,
        };
        passage.Faces.Bind(run => Typesetting.FaceRuns(shaping, run.Text, run.Style, passage.Culture)).Iter(run => Source.AddText(run.Text, run.Style));
        _context = Source.CodePoints.AsSlice();
        _runs = [.. Typesetting.Itemized(shaping, Source).OrderBy(static run => run.Text.Start)
            .Select(run => Typesetting.Shaped(shaping, run.Text, _context, run.Text.Start - _context.Start, run.Style,
                shaping.Instance(run.Typeface, run.Style), run.Direction, run.Visual, passage.Culture))];
        _ends = System.Array.ConvertAll(_runs, static run => run.End);
        _reach = new(() => [.. toSeq(_runs).Offsets(0f, static (reach, run) => reach + run.Width, static (run, reach) =>
            Enumerable.Range(run.Text.Start, run.Text.Length).Select(point => reach + run.Advance(run.Text.Start, point))).SelectMany(identity),
            _runs.Sum(static run => run.Width)]);
        _breaks = new(Breaks);
        _mark = new(Mark);
        _minContent = new(() => SingleLine ? float.Min(Natural.Size.Width, _mark.Value.Width)
            : _breaks.Value.Ends.Prepend(0).Zip(_breaks.Value.Measures, (first, measure) => Ranged(first, measure, measure).Width).DefaultIfEmpty().Max());
        _unbroken = Source.Length is 0 ? []
            : Enumerable.Range(0, Source.Length).Any(point => Hard(_context[point])) ? Wrapped(float.PositiveInfinity)
            : [Ranged(0, Source.Length, Measured(Source.Length, 0))];
        _natural = new(() => At(float.PositiveInfinity));
    }

    internal Passage Passage { get; }
    internal TextBlock Source { get; }
    internal Typeset Natural => _natural.Value;
    internal float MinContent => _minContent.Value;
    internal float Lean => Typesetting.Alignment(Passage.Alignment, Source.BaseDirection);
    private bool SingleLine => Passage.MaxLines.Exists(static max => max is 1);

    // --- [LINES]

    private sealed record Chunk(int Start, int End, Seq<Typeset.Run> Runs) {
        internal float Width { get; } = Typesetting.Width(Runs);
        internal (float Baseline, float Height) Metrics { get; } = Typeset.Line.Measure(Runs);
    }

    internal Typeset At(float width) {
        float available = float.IsFinite(width) ? width : float.PositiveInfinity;
        int most = Passage.MaxLines.IfNone(int.MaxValue);
        Seq<Chunk> flowed = (_unbroken.Take(most).ForAll(chunk => chunk.Width <= available) ? _unbroken : Wrapped(available)).Take(most);
        Seq<Chunk> chunks = Passage.MaxHeight.Map(max => flowed.Offsets(0f, static (top, chunk) => top
            + chunk.Metrics.Height, static (chunk, top) => (Chunk: chunk, Bottom: top + chunk.Metrics.Height))
            .TakeWhile(held => held.Bottom <= max).Map(static held => held.Chunk)).IfNone(flowed).Strict();
        bool clipped = chunks.Last.Map(static chunk => chunk.End).IfNone(0) < Source.Length || (SingleLine && chunks.Exists(chunk => chunk.Width > available));
        Seq<Chunk> plans = clipped ? Elided(chunks, available) : chunks;
        float box = float.IsFinite(available) ? available : plans.Map(static plan => plan.Width).DefaultIfEmpty().Max();
        Seq<Typeset.Line> lines = plans.Offsets(0f, static (top, plan) => top + plan.Metrics.Height, (plan, top) => Positioned(plan, top, box)).Strict();
        return new Typeset(this, width, lines, clipped || plans.Exists(plan => plan.Width > available));
    }

    private Seq<Chunk> Wrapped(float available) => toSeq(SuperEnumerable.Generate(Broken(0, available), chunk => Broken(chunk.End, available)).TakeUntil(chunk => chunk.End >= Source.Length));

    private Chunk Broken(int first, float available) {
        (int[] ends, int[] measures, int[] limits, float[] reaches) = _breaks.Value;
        float space = _reach.Value[first] + available + Passage.Style.FontSize;
        int nearest = Past(ends, first);
        int farthest = int.Clamp(Past(reaches, space) - 1, nearest, limits[nearest]);
        IEnumerable<int> stops = Runs(first, ends[nearest])
            .SelectMany(static run => run.Stops).Where(stop => stop > first && stop <= ends[nearest]).Distinct().Order();
        return (toSeq(Enumerable.Range(nearest, farthest - nearest + 1).Reverse()).Map(index => Ranged(first, ends[index], measures[index])).Find(chunk => chunk.Width <= available)
                || toSeq(stops.Where(stop => _reach.Value[stop] <= space).Reverse()).Map(stop => Ranged(first, stop, stop)).Find(chunk => chunk.Width <= available)
                || toSeq(stops).Head.Map(stop => Ranged(first, stop, stop)))
            .IfNone(() => Ranged(first, ends[nearest], ends[nearest]));
    }

    private Typeset.Line Positioned(Chunk plan, float top, float box) {
        bool rtl = Source.BaseDirection is TextDirection.RTL;
        Seq<(int Order, Typeset.Run Run)> ordered = plan.Runs.Map(static (run, order) => (Order: order, Run: run)).Strict();
        Seq<(int Order, Typeset.Run Run)> hanging = ordered.Filter(static held => held.Run.Kind is FontRunKind.TrailingWhitespace).Strict();
        Seq<(int Order, Typeset.Run Run)> placed = toSeq(ordered.Filter(static held => held.Run.Kind is not FontRunKind.TrailingWhitespace).AsEnumerable()
            .OrderBy(static held => held.Run.Visual)
            .ThenBy(static held => held.Run.Direction is TextDirection.RTL ? -held.Order : held.Order)).Strict();
        float origin = Lean * (box - plan.Width) - (rtl ? hanging.Sum(static held => held.Run.Width) : 0f);
        return new Typeset.Line(toSeq((rtl ? hanging.Rev() + placed : placed + hanging)
                .Offsets(origin, static (left, held) => left + held.Run.Width, static (held, left) => (held.Order, held.Run, X: left))
                .OrderBy(static held => held.Order)
                .Select(static held => (held.Run, held.X))).Strict(), plan.End, top, plan.Width, plan.Metrics);
    }

    // --- [BREAKS]

    private (int[] Ends, int[] Measures, int[] Limits, float[] Reaches) Breaks() {
        int[] ends = [.. Passage.Shaping.LineBreaks(Source.ToString(), Passage.Culture).Skip(1).Map(Source.CharacterToCodePointIndex)];
        int[] measures = [.. ends.Prepend(0).Zip(ends, (floor, end) => Measured(end, floor))];
        return (ends, measures,
            [.. Enumerable.Range(0, ends.Length).ScanRight((index, limit) => Hard(_context[ends[index] - 1]) ? index : limit)],
            System.Array.ConvertAll(measures, measure => _reach.Value[measure]));
    }

    private static bool Hard(int point) => UChar.GetIntPropertyValue(point, UProperty.Line_Break) is LineBreak.MandatoryBreak or LineBreak.CarriageReturn or LineBreak.LineFeed or LineBreak.NextLine;

    private static int Past<T>(T[] sorted, T sought) where T : IComparisonOperators<T, T, bool>
        => ~System.Array.BinarySearch(sorted, sought, Comparer<T>.Create(static (held, bound) => held <= bound ? -1 : 1));

    private IEnumerable<Typeset.Run> Runs(int first, int last)
        => _runs.Skip(Past(_ends, first)).TakeWhile(run => run.Text.Start < last);

    private int Measured(int end, int floor) => Enumerable.Range(floor + 1, end - floor).Reverse().FirstOrDefault(measure => _context[measure - 1] is not ' ' && !Hard(_context[measure - 1]), floor);

    private Chunk Ranged(int first, int last, int measure) {
        Slice<int> line = _context.SubSlice(first, last - first);
        return new Chunk(first, last, toSeq(from run in Runs(first, last)
                                            let start = int.Max(first, run.Text.Start)
                                            let stop = int.Min(last, run.End)
                                            let cut = int.Clamp(measure, start, stop)
                                            from piece in Seq((Begin: start, End: cut, Kind: FontRunKind.Normal), (Begin: cut, End: stop, Kind: FontRunKind.TrailingWhitespace))
                                            where piece.Begin < piece.End
                                            let direction = piece.Kind is FontRunKind.TrailingWhitespace ? Source.BaseDirection : run.Direction
                                            select direction == run.Direction && run.Cuts(piece.Begin) && run.Cuts(piece.End)
                                                ? run.Slice(piece.Begin, piece.End, piece.Kind)
                                                : Typesetting.Shaped(Passage.Shaping, _context.SubSlice(piece.Begin, piece.End - piece.Begin), line,
                                                    piece.Begin - first, run.Style, run.Typeface, direction, run.Visual, Passage.Culture, piece.Kind)).Strict());
    }

    // --- [ELISION]

    private Typeset.Run Mark() {
        const string Ellipsis = "…";
        Slice<int> points = new(Utf32Utils.ToUtf32(Ellipsis));
        TextStyle plain = Passage.Style with { Variant = None };
        TextStyle style = Typesetting.FaceRuns(Passage.Shaping, Ellipsis, plain, Passage.Culture).Head.Map(static run => run.Style).IfNone(plain);
        SKTypeface face = Passage.Shaping.Typeface(style);
        return Typesetting.Shaped(Passage.Shaping, points, points, 0, plain,
            Passage.Shaping.Instance(face, plain), Source.BaseDirection, 0f, Passage.Culture, FontRunKind.Ellipsis);
    }

    private Seq<Chunk> Elided(Seq<Chunk> chunks, float available)
        => toSeq(Enumerable.Range(1, chunks.Count).Reverse())
            .Map(count => (Kept: chunks.Take(count - 1), Last: Elided(chunks[count - 1], available)))
            .Find(held => Passage.MaxHeight.ForAll(max => held.Last.Metrics.Height + held.Kept.Sum(static chunk => chunk.Metrics.Height) <= max))
            .Map(static held => held.Kept.Add(held.Last).Strict()).IfNone([]);

    private Chunk Elided(Chunk chunk, float available) {
        int end = SingleLine ? _breaks.Value.Ends[_breaks.Value.Limits[0]] : chunk.End;
        Seq<Typeset.Run> entries = Ranged(chunk.Start, end, Measured(end, chunk.Start)).Runs.Filter(static run => run.Kind is not FontRunKind.TrailingWhitespace).Strict();
        Typeset.Run marker = _mark.Value;
        float budget = float.Max(0f, available - marker.Width);
        float headBudget = SingleLine ? budget * (float)Passage.Truncation : budget;
        float total = entries.Sum(static run => run.Width);
        Seq<(int At, float Prefix)> stops = toSeq(entries.Offsets(0f, static (sum, run) => sum + run.Width,
            static (run, reach) => run.Stops.Map(stop => (At: stop, Prefix: reach + run.Advance(run.Text.Start, stop))).AsEnumerable())
            .SelectMany(identity).DistinctBy(static stop => stop.At).OrderBy(static stop => stop.At)).Strict();
        return new Chunk(chunk.Start, end, (
            from head in stops.Rev()
            where head.Prefix <= headBudget
            let prefix = entries.Filter(run => run.Text.Start < head.At).Map(run => run.Slice(run.Text.Start, int.Min(head.At, run.End), run.Kind))
            from tail in stops.Filter(stop => stop.At >= head.At)
            where total - tail.Prefix <= budget - head.Prefix
            let joined = Joined(prefix.Add(marker) + entries.Filter(run => run.End > tail.At).Map(run => run.Slice(int.Max(tail.At, run.Text.Start), run.End, run.Kind)))
            where Typesetting.Width(joined) <= available
            select joined).Head.IfNone(() => [marker]));
    }

    private Seq<Typeset.Run> Joined(Seq<Typeset.Run> parts) {
        TextBlock display = new() { FontMapper = Passage.Shaping.Mapper, BaseDirection = Source.BaseDirection };
        parts.Iter(run => display.AddText(run.Text, run.Style));
        Slice<int> displayed = display.CodePoints.AsSlice();
        Seq<(Slice<int> Text, TextStyle Style, SKTypeface Typeface, TextDirection Direction, float Visual)> items = Typesetting.Itemized(Passage.Shaping, display);
        return (from piece in parts.Offsets(0, static (offset, run) => offset + run.Text.Length, static (run, at) => (Run: run, At: at))
                from item in items
                let begin = int.Max(piece.At, item.Text.Start)
                let end = int.Min(piece.At + piece.Run.Text.Length, item.Text.Start + item.Text.Length)
                where begin < end
                select Typesetting.Shaped(Passage.Shaping, piece.Run.Text.SubSlice(begin - piece.At, end - begin), displayed, begin, piece.Run.Style,
                    Passage.Shaping.Instance(item.Typeface, piece.Run.Style), item.Direction, item.Visual, Passage.Culture, piece.Run.Kind)).Strict();
    }
}
