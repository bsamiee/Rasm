using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using Meziantou.Framework;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;

namespace Rasm.Skia.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Passage(Shaping Shaping, CultureInfo Culture, TextStyle Style, Seq<(string Text, TextStyle Style)> Faces, TextAlignment Alignment, Option<int> MaxLines,
    Option<float> MaxHeight, Fraction Truncation);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Paragraph {

    // --- [STATE]

    private readonly int[]? _toDisplay;
    private readonly int[]? _toSource;
    private readonly Bidi.Result _bidi;
    private readonly Typeset.Run[] _runs;
    private readonly int[] _ends;
    private readonly Lazy<(int[] Ends, int[] Measures, int[] Limits, float[] Reaches)> _breaks;
    private readonly Lazy<float[]> _reach;
    private readonly Lazy<int[]> _graphemes;
    private readonly Lazy<(Typeset.Run Left, Typeset.Run Right)> _marks;
    private readonly Lazy<float> _minContent;
    private readonly Lazy<Typeset> _natural;
    private readonly Seq<Chunk> _unbroken;
    private const string Ellipsis = "…";

    internal Paragraph(Passage passage) {
        (Passage, Shaping shaping) = (passage, passage.Shaping);
        using Shaping.Scope scope = shaping.Borrow();
        (string rawText, Seq<(int Start, int Length, TextStyle Style)> rawStyles, string displayText, Seq<(int Start, int Length, TextStyle Style)> displayStyles, _toDisplay, _toSource) =
            Typesetting.Display(passage);
        DisplayText = displayText;
        _bidi = Bidi.Resolve(displayText, passage.Style.TextDirection, passage.Culture, displayStyles);
        Source = new TextSource(rawText, _bidi.BaseDirection, shaping, passage.Culture, rawStyles);
        _graphemes = new(() => [.. Source.GraphemeBoundaries.Map(ToDisplay).AsEnumerable().Distinct()]);
        (EmptyLineMetrics, CapHeight) = PrimaryMetrics(shaping, passage.Style);
        _runs = [.. Shaped(TextRuns.Itemize(shaping, displayText, displayStyles, _bidi, passage.Culture))];
        _ends = System.Array.ConvertAll(_runs, static run => run.End);
        _reach = new(() => {
            float[] reach = new float[DisplayText.Length + 1];
            float total = 0f;
            foreach (Typeset.Run run in _runs) {
                for (int offset = 0; offset < run.Length; offset++)
                    reach[run.Start + offset] = total + run.AdvanceTo(run.Start + offset);
                total += run.Width;
            }

            reach[DisplayText.Length] = total;
            return reach;
        });
        _breaks = new(Breaks);
        _marks = new(() => (Mark(TextDirection.LTR), Mark(TextDirection.RTL)));
        _minContent = new(() => SingleLine ? float.Min(Natural.Size.Width, _marks.Value.Left.Width)
            : _breaks.Value.Ends.Prepend(0).Zip(_breaks.Value.Measures, (first, measure) => Ranged(first, measure, measure).Width).DefaultIfEmpty().Max());
        Seq<int> hardStops = toSeq(HardStops()).Filter(end => end < displayText.Length).Add(displayText.Length);
        _unbroken = displayText.Length is 0 ? [] : 0.Cons(hardStops).Zip(hardStops, (first, end) => Ranged(first, end, Measured(end, first)));
        _natural = new(() => At(float.PositiveInfinity));
    }

    internal Passage Passage { get; }
    internal TextSource Source { get; }
    internal string DisplayText { get; }
    internal ReadOnlySpan<int> DisplayBoundaries => _graphemes.Value;
    internal (float Baseline, float Height) EmptyLineMetrics { get; }
    internal float CapHeight { get; }
    internal Typeset Natural => Passage.Shaping.Read(_natural);
    internal float MinContent => Passage.Shaping.Read(_minContent);
    internal float Lean => LeanAt(0);
    internal float LeanAt(int offset) => TextRuns.Alignment(Passage.Alignment, DirectionAt(offset));
    internal TextDirection DirectionAt(int offset) => Bidi.Direction(_bidi.LevelAt(offset));
    private bool SingleLine => Passage.MaxLines.Exists(static max => max is 1);

    internal int ToDisplay(int sourceOffset) => _toDisplay is null ? int.Clamp(sourceOffset, 0, Source.Length) : _toDisplay[int.Clamp(sourceOffset, 0, Source.Length)];

    internal int ToSource(int displayOffset) => _toSource is null ? int.Clamp(displayOffset, 0, DisplayText.Length) : _toSource[int.Clamp(displayOffset, 0, DisplayText.Length)];

    private static ((float Baseline, float Height) Size, float CapHeight) PrimaryMetrics(Shaping shaping, TextStyle style) {
        SKTypeface face = shaping.Instance(shaping.Typeface(style), style);
        using SKFont font = TextRuns.FontAt(face, style.FontSize);
        SKFontMetrics metrics = font.Metrics;
        float leading = ((metrics.Descent - metrics.Ascent) * (style.LineHeight - 1f) + metrics.Leading) / 2f;
        float baseline = float.Max(0f, leading - metrics.Ascent);
        float descent = float.Max(0f, leading + metrics.Descent);
        return ((baseline, float.Max(style.FontSize, baseline + descent)), metrics.CapHeight);
    }

    // --- [RUNS]

    private List<Typeset.Run> Shaped(Seq<(int Start, int Length, TextStyle Style, SKTypeface Typeface, byte Level)> items) {
        List<Typeset.Run> runs = [];
        float pen = 0f;
        foreach ((int start, int length, TextStyle style, SKTypeface typeface, byte level) in items) {
            float at = pen;
            Typeset.Run run = style.Tab.Filter(_ => DisplayText[start] is '\t').Match(
                Some: tab => TextRuns.Shaped(Passage.Shaping, " ", 0, start, length, style, typeface, level, Passage.Culture)
                    .Tabbed((MathF.Floor((at / tab.Column + 0.5f) / tab.Columns) + 1f) * tab.Columns * tab.Column - at, level, RunKind.Normal),
                None: () => TextRuns.Shaped(Passage.Shaping, DisplayText, start, start, length, style, typeface, level, Passage.Culture));
            int line = run.End;
            while (line > start && !EndsWithHardBreak(line))
                line--;
            pen = run.Width + (line > start ? -run.AdvanceTo(line) : pen);
            runs.Add(run);
        }

        return runs;
    }

    private Typeset.Run Reshaped(Typeset.Run run, string context, int contextOffset, int start, int length, byte level, RunKind kind)
        => run.IsTab ? run.Tabbed(run.Width, level, kind)
            : TextRuns.Shaped(Passage.Shaping, context, contextOffset, start, length, run.Style, run.Typeface, level, Passage.Culture, kind);

    // --- [LINES]

    private sealed record Chunk(int Start, int End, Seq<Typeset.Run> Runs, (float Baseline, float Height) FallbackMetrics, bool HardBreak = false) {
        internal float Width { get; } = TextRuns.Width(Runs);
        internal (float Baseline, float Height) Metrics { get; } = Typeset.Line.Measure(Runs, FallbackMetrics);
    }

    internal Typeset At(float width) {
        using Shaping.Scope scope = Passage.Shaping.Borrow();
        float available = float.IsFinite(width) ? float.Max(0f, width) : float.PositiveInfinity;
        int most = Passage.MaxLines.IfNone(int.MaxValue);
        Seq<Chunk> flowed = (_unbroken.Take(most).ForAll(chunk => chunk.Width <= available)
            ? _unbroken
            : toSeq(SuperEnumerable.Generate(Broken(0, available), chunk => Broken(chunk.End, available)).TakeUntil(chunk => chunk.End >= DisplayText.Length))).Take(most);
        Seq<Chunk> withTrailing = flowed.Count < most && flowed.Last.Exists(last => last.End == DisplayText.Length && last.HardBreak)
            ? flowed.Add(new Chunk(DisplayText.Length, DisplayText.Length, [], EmptyLineMetrics))
            : flowed;
        Seq<Chunk> chunks = Passage.MaxHeight.Map(max => withTrailing.Offsets(0f, static (top, chunk) => top
            + chunk.Metrics.Height, static (chunk, top) => (Chunk: chunk, Bottom: top + chunk.Metrics.Height))
            .TakeWhile(held => held.Bottom <= max).Map(static held => held.Chunk)).IfNone(withTrailing).Strict();
        bool clipped = chunks.Last.Map(static chunk => chunk.End).IfNone(0) < DisplayText.Length || (SingleLine && chunks.Exists(chunk => chunk.Width > available));
        Seq<Chunk> plans = clipped ? Elided(chunks, available) : chunks;
        float box = float.IsFinite(available) ? available : plans.Map(static plan => plan.Width).DefaultIfEmpty().Max();
        Seq<Typeset.Line> lines = plans.Offsets(0f, static (top, plan) => top + plan.Metrics.Height, (plan, top) => Positioned(plan, top, box)).Strict();
        return new Typeset(this, width, lines, clipped || plans.Exists(plan => plan.Width > available));
    }

    private Chunk Broken(int first, float available) {
        (int[] ends, int[] measures, int[] limits, float[] reaches) = _breaks.Value;
        float space = _reach.Value[first] + available;
        int nearest = Past(ends, first);
        int farthest = int.Clamp(Past(reaches, space), nearest, limits[nearest]);
        for (int index = farthest; index >= nearest; index--)
            if (Ranged(first, ends[index], measures[index]) is var candidate && candidate.Width <= available) {
                for (int following = index + 1; following <= limits[nearest]; following++) {
                    Chunk wider = Ranged(first, ends[following], measures[following]);
                    if (wider.Width > available)
                        break;
                    candidate = wider;
                }

                return candidate;
            }

        ReadOnlySpan<int> stops = DisplayBoundaries[Past(DisplayBoundaries, first)..Past(DisplayBoundaries, ends[nearest])];
        int fitting = 0;
        float[] reach = _reach.Value;
        while (fitting < stops.Length && reach[stops[fitting]] <= space)
            fitting++;
        for (int index = int.Min(fitting, stops.Length - 1); index > 0; index--)
            if (Ranged(first, stops[index], stops[index]) is var candidate && candidate.Width <= available)
                return candidate;
        return Ranged(first, stops[0], stops[0]);
    }

    private Typeset.Line Positioned(Chunk plan, float top, float box) {
        bool rtl = DirectionAt(plan.Start) is TextDirection.RTL;
        Seq<(int Order, Typeset.Run Run)> indexed = plan.Runs.Map(static (run, order) => (order, run));
        Seq<(int Order, Typeset.Run Run)> visual = _bidi.IsSimpleLtr ? indexed : Bidi.VisualOrder(indexed, static held => held.Run.BidiLevel);
        float hanging = rtl ? plan.Runs.Filter(static run => run.Kind is RunKind.TrailingWhitespace).Sum(static run => run.Width) : 0f;
        float x = LeanAt(plan.Start) * (box - plan.Width) - hanging;
        (Typeset.Run Run, float X)[] positions = new (Typeset.Run, float)[plan.Runs.Count];
        foreach ((int index, Typeset.Run run) in visual) {
            positions[index] = (run, x);
            x += run.Width;
        }

        return new Typeset.Line(toSeq(positions), plan.Start, plan.End, top, plan.Width, plan.Metrics, plan.HardBreak);
    }

    // --- [BREAKS]

    private (int[] Ends, int[] Measures, int[] Limits, float[] Reaches) Breaks() {
        int[] ends = [.. Passage.Shaping.LineBreaks(DisplayText, Passage.Culture).Skip(1)
            .Filter(end => DisplayBoundaries.BinarySearch(end) >= 0).AsEnumerable().Union(HardStops()).Append(DisplayText.Length).Distinct().Order()];
        int[] measures = [.. ends.Prepend(0).Zip(ends, (floor, end) => Measured(end, floor))];
        return (ends, measures,
            [.. Enumerable.Range(0, ends.Length).ScanRight((index, limit) => EndsWithHardBreak(ends[index]) ? index : limit)],
            System.Array.ConvertAll(measures, measure => _reach.Value[measure]));
    }

    private bool EndsWithHardBreak(int end) => end > 0 && IsHardBreakChar(DisplayText, end - 1);

    private IEnumerable<int> HardStops()
        => Enumerable.Range(1, DisplayText.Length).Where(end => EndsWithHardBreak(end)
            && (end == DisplayText.Length || DisplayText[end - 1] is not '\r' || DisplayText[end] is not '\n'));

    internal static bool IsHardBreakChar(string text, int index)
        => UnicodeProperties.GetLineBreakClass(text[index]) is UnicodeLineBreakClass.MandatoryBreak
            or UnicodeLineBreakClass.CarriageReturn or UnicodeLineBreakClass.LineFeed or UnicodeLineBreakClass.NextLine;

    internal static int Past<T>(ReadOnlySpan<T> sorted, T sought) where T : IComparisonOperators<T, T, bool> {
        (int first, int last) = (0, sorted.Length);
        while (first < last) {
            int middle = first + (last - first) / 2;
            (first, last) = sorted[middle] <= sought ? (middle + 1, last) : (first, middle);
        }

        return first;
    }

    private int Measured(int end, int floor) {
        int cursor = end;
        while (cursor > floor && (UnicodeProperties.GetLineBreakClass(DisplayText[cursor - 1]) is UnicodeLineBreakClass.Space || IsHardBreakChar(DisplayText, cursor - 1)
            || (DisplayText[cursor - 1] is '\t' && _runs[Past(_ends, cursor - 1)].IsTab)))
            cursor--;
        return cursor;
    }

    private Chunk Ranged(int first, int last, int measure) {
        bool hyphenated = first < last && last < DisplayText.Length && DisplayText[last - 1] is '\u00ad';
        byte[]? lineLevels = _bidi.IsSimpleLtr ? null : _bidi.LineLevels(first, last);
        Lazy<string> lineText = new(() => hyphenated ? $"{DisplayText.AsSpan(first, last - first - 1)}-" : DisplayText[first..last]);
        Seq<Typeset.Run> built = toSeq(
            from run in _runs.Skip(Past(_ends, first)).TakeWhile(run => run.Start < last)
            let start = int.Max(first, run.Start)
            let stop = int.Min(last, run.End)
            let cut = int.Clamp(measure, start, stop)
            from piece in new[] { (Start: start, End: cut, Kind: RunKind.Normal), (Start: cut, End: stop, Kind: RunKind.TrailingWhitespace) }
            where piece.Start < piece.End
            from segment in lineLevels is null ? Seq((piece.Start, piece.End, Level: (byte)0)) : Bidi.Segments(lineLevels.AsSpan(piece.Start - first, piece.End - piece.Start), piece.Start)
            let joinsLine = (segment.Start == first && first > 0 && run.Start == first && !EndsWithHardBreak(first))
                || (segment.End == last && last < DisplayText.Length && run.End == last && !EndsWithHardBreak(last))
            select !joinsLine && !(hyphenated && segment.End == last) && segment.Level == run.BidiLevel && run.Cuts(segment.Start) && run.Cuts(segment.End)
                ? run.Slice(segment.Start, segment.End, piece.Kind)
                : Reshaped(run, lineText.Value, segment.Start - first, segment.Start, segment.End - segment.Start, segment.Level, piece.Kind)).Strict();
        return new Chunk(first, last, built, EmptyLineMetrics, EndsWithHardBreak(last));
    }

    // --- [ELISION]

    private Typeset.Run Mark(TextDirection direction) {
        using Shaping.Scope scope = Passage.Shaping.Borrow();
        TextStyle plain = Passage.Style with { Variant = None, ReplacementCharacter = '\0', Case = TextCase.Written };
        Bidi.Result ellipsisBidi = Bidi.Resolve(Ellipsis, direction, Passage.Culture);
        (TextStyle style, SKTypeface typeface) = TextRuns.Itemize(Passage.Shaping, Ellipsis, [(0, Ellipsis.Length, plain)], ellipsisBidi, Passage.Culture).Head
            .Map(static item => (item.Style, item.Typeface))
            .IfNone(() => (plain, Passage.Shaping.Instance(Passage.Shaping.Typeface(plain), plain)));
        return TextRuns.Shaped(Passage.Shaping, Ellipsis, 0, 0, Ellipsis.Length, style, typeface, ellipsisBidi.BaseLevel, Passage.Culture, RunKind.Ellipsis);
    }

    private Seq<Chunk> Elided(Seq<Chunk> chunks, float available)
        => chunks.Offsets(0f, static (y, chunk) => y + chunk.Metrics.Height, static (chunk, y) => (Chunk: chunk, Y: y)).Rev()
            .Map((held, index) => (Keep: chunks.Count - index - 1, Last: Elided(held.Chunk, available), held.Y))
            .Find(held => Passage.MaxHeight.ForAll(max => held.Y + held.Last.Metrics.Height <= max))
            .Map(held => chunks.Take(held.Keep).Add(held.Last).Strict()).IfNone([]);

    private Chunk Elided(Chunk chunk, float available) {
        int end = SingleLine ? _unbroken.Head.Map(static first => first.End).IfNone(chunk.End) : chunk.End;
        int contentEnd = Measured(end, chunk.Start);
        TextDirection direction = DirectionAt(chunk.Start);
        Typeset.Run marker = direction is TextDirection.RTL ? _marks.Value.Right : _marks.Value.Left;
        float budget = available - marker.Width;
        float headBudget = SingleLine ? budget * (float)Passage.Truncation : budget;
        int[] stops = DisplayBoundaries[Past(DisplayBoundaries, chunk.Start - 1)..Past(DisplayBoundaries, contentEnd)].ToArray();
        float[] reach = _reach.Value;
        float[] widths = System.Array.ConvertAll(stops, stop => reach[stop] - reach[chunk.Start]);
        int head = int.Max(0, Past(widths, headBudget) - 1);
        int tail = int.Clamp(System.Array.BinarySearch(widths, widths[^1] - (budget - widths[head])) switch {
            < 0 and var after => ~after,
            var exact => exact,
        }, head, widths.Length - 1);
        Seq<Typeset.Run> runs = budget >= 0f
            ? toSeq(SuperEnumerable.Generate((Head: head, Tail: tail), Shrink).TakeWhile(static cut => cut.Head <= cut.Tail)
                .Select(cut => Joined((chunk.Start, stops[cut.Head]), (stops[cut.Tail], contentEnd), marker, direction)))
                .Find(runs => TextRuns.Width(runs) <= available).IfNone([marker])
            : [];
        return new Chunk(chunk.Start, end, runs, EmptyLineMetrics);

        (int Head, int Tail) Shrink((int Head, int Tail) cut)
            => (cut.Head, cut.Tail) switch {
                ( > 0, _) when cut.Tail == widths.Length - 1 || widths[cut.Head] >= widths[^1] - widths[cut.Tail] => (cut.Head - 1, cut.Tail),
                (_, _) when cut.Tail < widths.Length - 1 => (cut.Head, cut.Tail + 1),
                _ => (1, 0),
            };
    }

    private Seq<Typeset.Run> Joined((int Start, int End) head, (int Start, int End) tail, Typeset.Run marker, TextDirection direction) {
        Seq<(Typeset.Run Run, int Start, int Length, int Offset)> pieces = Sections(head)
            .Add((marker, 0, Ellipsis.Length, head.End - head.Start)) + Sections(tail, head.End - head.Start + Ellipsis.Length);
        string displayed = string.Concat(DisplayText.AsSpan(head.Start..head.End), Ellipsis, DisplayText.AsSpan(tail.Start..tail.End));
        Bidi.Result displayBidi = Bidi.Resolve(displayed, direction, Passage.Culture,
            pieces.Map(static piece => (piece.Offset, piece.Length, piece.Run.Style)));
        return toSeq(from piece in pieces
                     from segment in Bidi.Segments(displayBidi.Levels.Span.Slice(piece.Offset, piece.Length), piece.Offset)
                     select Reshaped(piece.Run, displayed, segment.Start, piece.Start + segment.Start - piece.Offset, segment.End - segment.Start,
                         segment.Level, piece.Run.Kind)).Strict();

        Seq<(Typeset.Run Run, int Start, int Length, int Offset)> Sections((int Start, int End) range, int offset = 0)
            => toSeq(from run in _runs.Skip(Past(_ends, range.Start)).TakeWhile(run => run.Start < range.End)
                     let start = int.Max(run.Start, range.Start)
                     select (run, start, int.Min(run.End, range.End) - start, offset + start - range.Start));
    }
}
