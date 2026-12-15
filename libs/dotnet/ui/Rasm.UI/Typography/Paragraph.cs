using System.Collections.Generic;
using System.Globalization;
using ICU4N;
using ICU4N.Globalization;
using ICU4N.Text;
using Rasm.UI.Editing.Values;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;
using Topten.RichTextKit.Utils;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Passage(Shaping Shaping, CultureInfo Culture, TextStyle Style, Seq<(string Text, TextStyle Style)> Faces, TextAlignment Alignment, Option<int> MaxLines,
    Option<float> MaxHeight, Fraction Truncation);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Paragraph {

    // --- [STATE]

    private static readonly IComparer<float> s_afterReach = Comparer<float>.Create(static (held, sought) => held <= sought ? -1 : 1);
    private static readonly IComparer<int> s_afterPoint = Comparer<int>.Create(static (held, sought) => held <= sought ? -1 : 1);
    private static readonly int[] s_mandatory = ['\n', '\v', '\f', '\r', 0x85, 0x2028, 0x2029];
    private readonly Slice<int> _context;
    private readonly Seq<Typeset.Run> _runs;
    private readonly Lazy<(int[] Ends, int[] Measures, int[] Limits, float[] Reaches)> _breaks;
    private readonly Lazy<float[]> _reach;
    private readonly Lazy<Typeset.Run> _mark;
    private readonly Lazy<float> _minContent;
    private readonly Lazy<Typeset> _natural;
    private readonly Seq<Chunk> _unbroken;

    internal Paragraph(Passage passage) {
        (Passage, Shaping shaping) = (passage, passage.Shaping);
        Source = new TextBlock { FontMapper = shaping.Mapper, BaseDirection = passage.Culture.TextInfo.IsRightToLeft ? TextDirection.RTL : TextDirection.LTR };
        passage.Faces.Bind(run => Typesetting.FaceRuns(shaping, run.Text, run.Style, passage.Culture)).Iter(run => Source.AddText(run.Text, run.Style));
        _context = Source.CodePoints.AsSlice();
        _runs = Typesetting.Itemized(shaping, Source)
            .Map(run => Typesetting.Shaped(shaping, run.Text, _context, run.Text.Start - _context.Start, run.Style, shaping.Instance(run.Typeface, run.Style), run.Direction, passage.Culture)).Strict();
        _reach = new(() => [.. _runs.Offsets(0f, static (reach, run) => reach + run.Width, static (run, reach) => Enumerable.Range(run.Text.Start, run.Text.Length).Select(point => reach + run.Advance(run.Text.Start, point))).SelectMany(identity),
            _runs.Fold(0f, static (reach, run) => reach + run.Width)]);
        _breaks = new(Breaks);
        _mark = new(Mark);
        _minContent = new(() => SingleLine ? _mark.Value.Width
            : toSeq(_breaks.Value.Ends.Prepend(0).Zip(_breaks.Value.Measures)).Fold(0f, (widest, segment) => float.MaxNumber(widest, Typesetting.Width(Ranged(segment.First, segment.Second, segment.Second)))));
        _unbroken = Source.Length is 0 ? []
            : _context.AsSpan().ContainsAny(s_mandatory) ? Wrapped(float.PositiveInfinity)
            : [new Chunk(0, Source.Length, Ranged(0, Source.Length, Measured(Source.Length, 0)))];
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
        internal float Height { get; } = Typeset.Line.Measure(Runs).Height;
    }

    internal Typeset At(float width) {
        float available = float.IsFinite(width) ? width : float.PositiveInfinity;
        int most = Passage.MaxLines.IfNone(int.MaxValue);
        Seq<Chunk> flowed = (_unbroken.Take(most).ForAll(chunk => chunk.Width <= available) ? _unbroken : Wrapped(available)).Take(most);
        Seq<Chunk> chunks = Passage.MaxHeight.Map(max => toSeq(flowed.Offsets(0f, static (top, chunk) => top + chunk.Height, static (chunk, top) => (Chunk: chunk, Bottom: top + chunk.Height))
            .TakeWhile(held => held.Bottom <= max).Select(static held => held.Chunk))).IfNone(flowed).Strict();
        bool clipped = chunks.Last.Map(static chunk => chunk.End).IfNone(0) < Source.Length || (SingleLine && chunks.Exists(chunk => chunk.Width > available));
        Seq<Chunk> plans = clipped ? Elided(chunks, available) : chunks;
        float box = float.IsFinite(available) ? available : plans.Fold(0f, static (widest, plan) => float.MaxNumber(widest, plan.Width));
        Seq<Typeset.Line> lines = toSeq(plans.Offsets(0f, static (top, plan) => top + plan.Height, (plan, top) => Positioned(plan, top, box))).Strict();
        return new Typeset(this, width, lines, clipped || plans.Exists(plan => plan.Width > available));
    }

    private Seq<Chunk> Wrapped(float available)
        => toSeq(SuperEnumerable.Generate(Broken(0, available), chunk => Broken(chunk.End, available)).TakeUntil(chunk => chunk.End >= Source.Length));

    private Chunk Broken(int first, float available) {
        (int[] ends, int[] measures, int[] limits, float[] reaches) = _breaks.Value;
        float space = _reach.Value[first] + available + Passage.Style.FontSize;
        int nearest = ~System.Array.BinarySearch(ends, first, s_afterPoint);
        int farthest = int.Clamp(~System.Array.BinarySearch(reaches, space, s_afterReach) - 1, nearest, limits[nearest]);
        return toSeq(Enumerable.Range(0, farthest - nearest + 1)).Map(back => new Chunk(first, ends[farthest - back], Ranged(first, ends[farthest - back], measures[farthest - back]))).Find(chunk => chunk.Width <= available)
            .IfNone(() => {
                Seq<int> stops = toSeq(_runs.Filter(run => run.End > first && run.Text.Start < ends[nearest]).Bind(static run => run.Stops).Filter(stop => stop > first && stop <= ends[nearest]).Distinct().Order()).Strict();
                return (stops.Filter(stop => _reach.Value[stop] <= space).Rev().Map(stop => new Chunk(first, stop, Ranged(first, stop, stop))).Find(chunk => chunk.Width <= available)
                    || stops.Head.Map(stop => new Chunk(first, stop, Ranged(first, stop, stop)))).IfNone(() => new Chunk(first, ends[nearest], Ranged(first, ends[nearest], ends[nearest])));
            });
    }

    private Typeset.Line Positioned(Chunk plan, float top, float box) {
        bool rtl = Source.BaseDirection is TextDirection.RTL;
        float origin = Lean * (box - plan.Width) - (rtl ? plan.Runs.Filter(static run => run.Kind is FontRunKind.TrailingWhitespace).Fold(0f, static (sum, run) => sum + run.Width) : 0f);
        Seq<(TextDirection Direction, Seq<Typeset.Run> Runs, float Width)> groups = toSeq(plan.Runs.AsEnumerable().GroupAdjacent(static run => run.Direction,
            static (direction, members) => (direction, toSeq(members), members.Sum(static run => run.Width)))).Strict();
        float extent = groups.Fold(0f, static (sum, directional) => sum + directional.Width);
        return new Typeset.Line(toSeq(
            groups.Offsets(0f, static (sum, held) => sum + held.Width, (held, start) => (held.Direction, held.Runs, held.Width, Left: origin + (rtl ? extent - start - held.Width : start))).SelectMany(static directional =>
                directional.Runs.Offsets(0f, static (sum, run) => sum + run.Width, (run, start) => (run, directional.Left + (directional.Direction is TextDirection.LTR ? start : directional.Width - start - run.Width))))).Strict(), plan.End, top);
    }

    // --- [BREAKS]

    private (int[] Ends, int[] Measures, int[] Limits, float[] Reaches) Breaks() {
        BreakIterator iterator = Passage.Shaping.LineBreaks(Passage.Culture);
        iterator.SetText(Source.ToString());
        int[] ends = [.. SuperEnumerable.Generate(iterator.First(), _ => iterator.Next()).TakeWhile(static next => next != BreakIterator.Done).Select(Source.CharacterToCodePointIndex).Where(static end => end > 0)];
        int[] measures = [.. ends.Select((end, index) => Measured(end, index is 0 ? 0 : ends[index - 1]))];
        int[] required = [.. Enumerable.Range(0, ends.Length).Where(index => index == ends.Length - 1 || s_mandatory.Contains(_context[ends[index] - 1]))];
        return (ends, measures,
            [.. Enumerable.Range(0, ends.Length).Select(index => required[System.Array.BinarySearch(required, index) switch { < 0 and var next => ~next, var at => at }])],
            System.Array.ConvertAll(measures, measure => _reach.Value[measure]));
    }

    private int Measured(int end, int floor)
        => Enumerable.Range(0, end - floor).Select(back => end - back).FirstOrDefault(measure => _context[measure - 1] is not ' ' && UChar.GetIntPropertyValue(_context[measure - 1], UProperty.Line_Break)
            is not (LineBreak.Space or LineBreak.CarriageReturn or LineBreak.LineFeed or LineBreak.NextLine or LineBreak.MandatoryBreak), floor);

    private Seq<Typeset.Run> Ranged(int first, int last, int measure) {
        Slice<int> line = _context.SubSlice(first, last - first);
        return (from run in _runs
                where run.End > first && run.Text.Start < last
                let start = int.Max(first, run.Text.Start)
                let stop = int.Min(last, run.End)
                let cut = int.Clamp(measure, start, stop)
                from piece in Seq((Begin: start, End: cut, Kind: FontRunKind.Normal), (Begin: cut, End: stop, Kind: FontRunKind.TrailingWhitespace))
                where piece.Begin < piece.End
                let direction = piece.Kind is FontRunKind.TrailingWhitespace ? Source.BaseDirection : run.Direction
                select direction == run.Direction && run.Cuts(piece.Begin) && run.Cuts(piece.End)
                    ? run.Slice(piece.Begin, piece.End, piece.Kind)
                    : Typesetting.Shaped(Passage.Shaping, _context.SubSlice(piece.Begin, piece.End - piece.Begin), line, piece.Begin - first, run.Style, run.Typeface, direction, Passage.Culture, piece.Kind)).Strict();
    }

    // --- [ELISION]

    private Typeset.Run Mark() {
        Slice<int> points = new(Utf32Utils.ToUtf32("…"));
        TextStyle plain = Passage.Style with { Variant = None };
        SKTypeface face = FontFallback.GetFontRuns(points, Passage.Shaping.Mapper.TypefaceFromStyle(plain, ignoreFontVariants: true)).First().Typeface;
        return Typesetting.Shaped(Passage.Shaping, points, points, 0, plain, Passage.Shaping.Instance(face, plain), Source.BaseDirection, Passage.Culture, FontRunKind.Ellipsis);
    }

    private Seq<Chunk> Elided(Seq<Chunk> chunks, float available)
        => toSeq(Enumerable.Range(1, chunks.Count)).Rev()
            .Map(count => (Kept: chunks.Take(count - 1), Last: Elided(chunks[count - 1], available)))
            .Find(held => Passage.MaxHeight.ForAll(max => held.Kept.Fold(held.Last.Height, static (height, chunk) => height + chunk.Height) <= max))
            .Map(static held => held.Kept.Add(held.Last).Strict()).IfNone([]);

    private Chunk Elided(Chunk chunk, float available) {
        int end = SingleLine ? _breaks.Value.Ends[_breaks.Value.Limits[0]] : chunk.End;
        Seq<Typeset.Run> entries = Ranged(chunk.Start, end, Measured(end, chunk.Start)).Filter(static run => run.Kind is not FontRunKind.TrailingWhitespace).Strict();
        Typeset.Run marker = _mark.Value;
        float budget = float.Max(0f, available - marker.Width);
        float headBudget = SingleLine ? budget * (float)Passage.Truncation : budget;
        float total = entries.Fold(0f, static (sum, run) => sum + run.Width);
        Seq<(int At, float Prefix)> stops = toSeq(entries.Offsets(0f, static (sum, run) => sum + run.Width, static (run, reach) => run.Stops.Map(stop => (At: stop, Prefix: reach + run.Advance(run.Text.Start, stop))).AsEnumerable())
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
        Seq<(Slice<int> Text, TextStyle Style, SKTypeface Typeface, TextDirection Direction)> items = Typesetting.Itemized(Passage.Shaping, display);
        return toSeq(from piece in parts.Offsets(0, static (offset, run) => offset + run.Text.Length, static (run, at) => (Run: run, At: at))
                     from item in items.AsEnumerable()
                     let begin = int.Max(piece.At, item.Text.Start)
                     let end = int.Min(piece.At + piece.Run.Text.Length, item.Text.Start + item.Text.Length)
                     where begin < end
                     select Typesetting.Shaped(Passage.Shaping, piece.Run.Text.SubSlice(begin - piece.At, end - begin), displayed, begin, piece.Run.Style, Passage.Shaping.Instance(item.Typeface, piece.Run.Style), item.Direction, Passage.Culture, piece.Run.Kind)).Strict();
    }
}
