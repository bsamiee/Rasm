using System.Collections.Generic;
using System.Globalization;
using Meziantou.Framework;
using Rasm.Traversals;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class Paragraph {
    private sealed record Chunk(int Start, int End, Seq<GlyphRun> Runs, (float Baseline, float Height) FallbackMetrics, bool HardBreak = false) {
        internal float Width { get; } = TextRuns.Width(Runs);
        internal (float Baseline, float Height) Metrics { get; } = GlyphRun.Extent(Runs, FallbackMetrics);
    }

    private readonly CasedText _text;
    private readonly TextStyle _style;
    private readonly Bidi _bidi;
    private readonly GlyphRun[] _runs;
    private readonly int[] _ends;
    private readonly Lazy<(int[] Ends, int[] Measures, int[] Limits, float[] Reaches)> _breaks;
    private readonly Lazy<float[]> _reach;
    private readonly Lazy<int[]> _graphemes;
    private readonly Lazy<(GlyphRun Left, GlyphRun Right)> _marks;
    private readonly Lazy<float> _minContent;
    private readonly Lazy<TextLayout> _natural;
    private readonly Seq<Chunk> _unbroken;
    private const string Ellipsis = "…";

    public Passage Passage { get; }
    internal TextSource Source { get; }
    internal string DisplayText => _text.Shown;
    internal (float Baseline, float Height) EmptyLineMetrics { get; }
    public float CapHeight { get; }

    public Paragraph(Passage passage) {
        (Passage, FontCollection fonts) = (passage, passage.Fonts);
        using FontCollection.Scope scope = fonts.Borrow();
        _style = TextStyle.Of(fonts, passage.Face);
        _text = CasedText.Of(_style, passage.Runs.Map((run, index) => (run.Text,
            (ReferenceEquals(run.Face, passage.Face) ? _style : TextStyle.Of(fonts, run.Face)) with { Language = run.Language, Group = run.Group, Source = index })).Strict(), passage.Culture);
        _bidi = new Bidi(DisplayText, _style.TextDirection, passage.Culture, _text.ShownStyles);
        Source = new TextSource(_text.Written, _bidi.BaseDirection, passage.Culture, _text.WrittenStyles);
        _graphemes = new(() => [.. Source.GraphemeBoundaries.Map(_text.ToShown).AsEnumerable().Distinct()]);
        (EmptyLineMetrics, CapHeight) = PrimaryMetrics(fonts, _style);
        _runs = [.. Shaped(TextRuns.Itemize(fonts, DisplayText, _text.ShownStyles, _bidi, passage.Culture))];
        _ends = System.Array.ConvertAll(_runs, static run => run.End);
        _reach = new(() => {
            float[] reach = new float[DisplayText.Length + 1];
            float total = 0f;
            foreach (GlyphRun run in _runs) {
                for (int offset = 0; offset < run.Length; offset++)
                    reach[run.Start + offset] = total + run.AdvanceTo(run.Start + offset);
                total += run.Width;
            }

            reach[DisplayText.Length] = total;
            return reach;
        });
        _breaks = new(Breaks);
        _marks = new(() => (Mark(TextDirection.LeftToRight), Mark(TextDirection.RightToLeft)));
        _minContent = new(() => SingleLine ? float.Min(Natural.Size.Width, _marks.Value.Left.Width)
            : _breaks.Value.Ends.Prepend(0).Zip(_breaks.Value.Measures, (first, measure) => Ranged(first, measure, measure).Width).DefaultIfEmpty().Max());
        Seq<int> hardStops = toSeq(HardStops()).Filter(end => end < DisplayText.Length).Add(DisplayText.Length);
        _unbroken = DisplayText.Length is 0 ? [] : 0.Cons(hardStops).Zip(hardStops, (first, end) => Ranged(first, end, Measured(end, first)));
        _natural = new(() => At(float.PositiveInfinity));
    }

    internal ReadOnlySpan<int> DisplayBoundaries => _graphemes.Value;

    public TextLayout Natural => Passage.Fonts.Read(_natural);
    public float MinContent => Passage.Fonts.Read(_minContent);
    internal float Lean => LeanAt(0);
    internal float LeanAt(int offset) => TextRuns.Alignment(Passage.Style.Alignment, DirectionAt(offset));
    internal TextDirection DirectionAt(int offset) => Bidi.Direction(_bidi.LevelAt(offset));
    private bool SingleLine => Passage.Style.MaxLines.Exists(static max => max is 1);

    internal int ToDisplay(int sourceOffset) => _text.ToShown(sourceOffset);

    internal int ToSource(int displayOffset) => _text.ToWritten(displayOffset);

    private static ((float Baseline, float Height) Size, float CapHeight) PrimaryMetrics(FontCollection fonts, TextStyle style) {
        SKTypeface face = fonts.Instance(fonts.Typeface(style), style);
        using SKFont font = TextRuns.FontAt(face, style.FontSize);
        SKFontMetrics metrics = font.Metrics;
        float leading = ((metrics.Descent - metrics.Ascent) * (style.LineHeight - 1f) + metrics.Leading) / 2f;
        float baseline = float.Max(0f, leading - metrics.Ascent);
        float descent = float.Max(0f, leading + metrics.Descent);
        return ((baseline, float.Max(style.FontSize, baseline + descent)), metrics.CapHeight);
    }

    // --- [RUNS]

    private List<GlyphRun> Shaped(Seq<(int Start, int Length, TextStyle Style, SKTypeface Typeface, byte Level)> items) {
        List<GlyphRun> runs = [];
        float pen = 0f;
        foreach ((int start, int length, TextStyle style, SKTypeface typeface, byte level) in items) {
            float at = pen;
            GlyphRun run = style.Tab.Filter(_ => DisplayText[start] is '\t').Match(
                Some: tab => TextRuns.Shaped(Passage.Fonts, " ", 0, start, length, style, typeface, level, Passage.Culture)
                    .Tabbed((MathF.Floor((at / tab.Column + 0.5f) / tab.Columns) + 1f) * tab.Columns * tab.Column - at, level, RunKind.Normal),
                None: () => TextRuns.Shaped(Passage.Fonts, DisplayText, start, start, length, style, typeface, level, Passage.Culture));
            int line = run.End;
            while (line > start && !EndsWithHardBreak(line))
                line--;
            pen = run.Width + (line > start ? -run.AdvanceTo(line) : pen);
            runs.Add(run);
        }

        return runs;
    }

    private GlyphRun Reshaped(GlyphRun run, string context, int contextOffset, int start, int length, byte level, RunKind kind)
        => run.IsTab ? run.Tabbed(run.Width, level, kind)
            : TextRuns.Shaped(Passage.Fonts, context, contextOffset, start, length, run.Style, run.Typeface, level, Passage.Culture, kind);

    // --- [LINES]

    public TextLayout At(float width) {
        using FontCollection.Scope scope = Passage.Fonts.Borrow();
        float available = float.IsFinite(width) ? float.Max(0f, width) : float.PositiveInfinity;
        int most = Passage.Style.MaxLines.IfNone(int.MaxValue);
        Seq<Chunk> flowed = (_unbroken.Take(most).ForAll(chunk => chunk.Width <= available)
            ? _unbroken
            : toSeq(SuperEnumerable.Generate(Broken(0, available), chunk => Broken(chunk.End, available)).TakeUntil(chunk => chunk.End >= DisplayText.Length))).Take(most);
        Seq<Chunk> withTrailing = flowed.Count < most && flowed.Last.Exists(last => last.End == DisplayText.Length && last.HardBreak)
            ? flowed.Add(new Chunk(DisplayText.Length, DisplayText.Length, [], EmptyLineMetrics))
            : flowed;
        Seq<Chunk> chunks = Passage.Style.MaxHeight.Map(max => withTrailing.Offsets(0f, static (top, chunk) => top
            + chunk.Metrics.Height, static (chunk, top) => (Chunk: chunk, Bottom: top + chunk.Metrics.Height))
            .TakeWhile(held => held.Bottom <= max).Map(static held => held.Chunk)).IfNone(withTrailing).Strict();
        bool clipped = chunks.Last.Map(static chunk => chunk.End).IfNone(0) < DisplayText.Length || (SingleLine && chunks.Exists(chunk => chunk.Width > available));
        Seq<Chunk> plans = clipped ? Elided(chunks, available) : chunks;
        float box = float.IsFinite(available) ? available : plans.Map(static plan => plan.Width).DefaultIfEmpty().Max();
        Seq<TextLine> lines = plans.Offsets(0f, static (top, plan) => top + plan.Metrics.Height, (plan, top) => Positioned(plan, top, box)).Strict();
        return new TextLayout(this, width, lines, clipped || plans.Exists(plan => plan.Width > available));
    }

    private Chunk Broken(int first, float available) {
        (int[] ends, int[] measures, int[] limits, float[] reaches) = _breaks.Value;
        float space = _reach.Value[first] + available;
        int nearest = ends.UpperBound(first);
        int farthest = int.Clamp(reaches.UpperBound(space), nearest, limits[nearest]);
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

        ReadOnlySpan<int> stops = DisplayBoundaries[DisplayBoundaries.UpperBound(first)..DisplayBoundaries.UpperBound(ends[nearest])];
        int fitting = 0;
        float[] reach = _reach.Value;
        while (fitting < stops.Length && reach[stops[fitting]] <= space)
            fitting++;
        for (int index = int.Min(fitting, stops.Length - 1); index > 0; index--)
            if (Ranged(first, stops[index], stops[index]) is var candidate && candidate.Width <= available)
                return candidate;
        return Ranged(first, stops[0], stops[0]);
    }

    private TextLine Positioned(Chunk broken, float top, float box) {
        Chunk plan = Passage.Style.Alignment is TextAlignment.Justified && !broken.HardBreak && broken.End < DisplayText.Length && broken.Width < box
            && !broken.Runs.Exists(static run => run.Kind is RunKind.Ellipsis)
            ? new Chunk(broken.Start, broken.End, Justification.Widened(broken.Runs, DisplayText, box - broken.Width), EmptyLineMetrics) : broken;
        bool rtl = DirectionAt(plan.Start) is TextDirection.RightToLeft;
        Seq<(int Order, GlyphRun Run)> indexed = plan.Runs.Map(static (run, order) => (order, run));
        Seq<(int Order, GlyphRun Run)> visual = _bidi.IsLeftToRight ? indexed : Bidi.VisualOrder(indexed, static held => held.Run.BidiLevel);
        float hanging = rtl ? plan.Runs.Filter(static run => run.Kind is RunKind.TrailingWhitespace).Sum(static run => run.Width) : 0f;
        float x = LeanAt(plan.Start) * (box - plan.Width) - hanging;
        (GlyphRun Run, float X)[] positions = new (GlyphRun, float)[plan.Runs.Count];
        foreach ((int index, GlyphRun run) in visual) {
            positions[index] = (run, x);
            x += run.Width;
        }

        int contentEnd = plan.End;
        while (plan.HardBreak && contentEnd > plan.Start && IsHardBreakChar(DisplayText, contentEnd - 1))
            contentEnd--;
        return new TextLine(toSeq(positions), plan.Start, plan.End, contentEnd) {
            Range = (ToSource(plan.Start), ToSource(contentEnd)),
            Top = top,
            Width = plan.Width,
            Baseline = top + plan.Metrics.Baseline,
            Height = plan.Metrics.Height,
            HardBreak = plan.HardBreak,
        };
    }

    // --- [BREAKS]

    private (int[] Ends, int[] Measures, int[] Limits, float[] Reaches) Breaks() {
        int[] ends = [.. Passage.Fonts.LineBreaks(DisplayText, Passage.Culture).Skip(1)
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

    private int Measured(int end, int floor) {
        int cursor = end;
        while (cursor > floor && (UnicodeProperties.GetLineBreakClass(DisplayText[cursor - 1]) is UnicodeLineBreakClass.Space || IsHardBreakChar(DisplayText, cursor - 1)
            || (DisplayText[cursor - 1] is '\t' && _runs[_ends.UpperBound(cursor - 1)].IsTab)))
            cursor--;
        return cursor;
    }

    private Chunk Ranged(int first, int last, int measure) {
        bool hyphenated = first < last && last < DisplayText.Length && DisplayText[last - 1] is '\u00ad';
        byte[]? lineLevels = _bidi.IsLeftToRight ? null : _bidi.LineLevels(first, last);
        Lazy<string> lineText = new(() => hyphenated ? $"{DisplayText.AsSpan(first, last - first - 1)}-" : DisplayText[first..last]);
        Seq<GlyphRun> built = toSeq(
            from run in _runs.Skip(_ends.UpperBound(first)).TakeWhile(run => run.Start < last)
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

    private GlyphRun Mark(TextDirection direction) {
        using FontCollection.Scope scope = Passage.Fonts.Borrow();
        TextStyle plain = _style with { Variant = None, ReplacementCharacter = '\0', Case = TextCase.Written };
        Bidi ellipsisBidi = new(Ellipsis, direction, Passage.Culture);
        (TextStyle style, SKTypeface typeface) = TextRuns.Itemize(Passage.Fonts, Ellipsis, [(0, Ellipsis.Length, plain)], ellipsisBidi, Passage.Culture).Head
            .Map(static item => (item.Style, item.Typeface))
            .IfNone(() => (plain, Passage.Fonts.Instance(Passage.Fonts.Typeface(plain), plain)));
        return TextRuns.Shaped(Passage.Fonts, Ellipsis, 0, 0, Ellipsis.Length, style, typeface, ellipsisBidi.BaseLevel, Passage.Culture, RunKind.Ellipsis);
    }

    private Seq<Chunk> Elided(Seq<Chunk> chunks, float available)
        => chunks.Offsets(0f, static (y, chunk) => y + chunk.Metrics.Height, static (chunk, y) => (Chunk: chunk, Y: y)).Rev()
            .Map((held, index) => (Keep: chunks.Count - index - 1, Last: Elided(held.Chunk, available), held.Y))
            .Find(held => Passage.Style.MaxHeight.ForAll(max => held.Y + held.Last.Metrics.Height <= max))
            .Map(held => chunks.Take(held.Keep).Add(held.Last).Strict()).IfNone([]);

    private Chunk Elided(Chunk chunk, float available) {
        int end = SingleLine ? _unbroken.Head.Map(static first => first.End).IfNone(chunk.End) : chunk.End;
        int contentEnd = Measured(end, chunk.Start);
        TextDirection direction = DirectionAt(chunk.Start);
        GlyphRun marker = direction is TextDirection.RightToLeft ? _marks.Value.Right : _marks.Value.Left;
        float budget = available - marker.Width;
        float headBudget = SingleLine ? budget * Passage.Style.Truncation : budget;
        int[] stops = DisplayBoundaries[DisplayBoundaries.UpperBound(chunk.Start - 1)..DisplayBoundaries.UpperBound(contentEnd)].ToArray();
        float[] reach = _reach.Value;
        float[] widths = System.Array.ConvertAll(stops, stop => reach[stop] - reach[chunk.Start]);
        int head = int.Max(0, widths.UpperBound(headBudget) - 1);
        int tail = int.Clamp(System.Array.BinarySearch(widths, widths[^1] - (budget - widths[head])) switch {
            < 0 and var after => ~after,
            var exact => exact,
        }, head, widths.Length - 1);
        Seq<GlyphRun> runs = budget >= 0f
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

    private Seq<GlyphRun> Joined((int Start, int End) head, (int Start, int End) tail, GlyphRun marker, TextDirection direction) {
        Seq<(GlyphRun Run, int Start, int Length, int Offset)> pieces = Sections(head)
            .Add((marker, 0, Ellipsis.Length, head.End - head.Start)) + Sections(tail, head.End - head.Start + Ellipsis.Length);
        string displayed = string.Concat(DisplayText.AsSpan(head.Start..head.End), Ellipsis, DisplayText.AsSpan(tail.Start..tail.End));
        Bidi displayBidi = new(displayed, direction, Passage.Culture,
            pieces.Map(static piece => (piece.Offset, piece.Length, piece.Run.Style)));
        return toSeq(from piece in pieces
                     from segment in Bidi.Segments(displayBidi.Levels.Span.Slice(piece.Offset, piece.Length), piece.Offset)
                     select Reshaped(piece.Run, displayed, segment.Start, piece.Start + segment.Start - piece.Offset, segment.End - segment.Start,
                         segment.Level, piece.Run.Kind)).Strict();

        Seq<(GlyphRun Run, int Start, int Length, int Offset)> Sections((int Start, int End) range, int offset = 0)
            => toSeq(from run in _runs.Skip(_ends.UpperBound(range.Start)).TakeWhile(run => run.Start < range.End)
                     let start = int.Max(run.Start, range.Start)
                     select (run, start, int.Min(run.End, range.End) - start, offset + start - range.Start));
    }
}
