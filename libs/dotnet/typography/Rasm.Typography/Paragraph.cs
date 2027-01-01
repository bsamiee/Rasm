using System.Globalization;
using System.Text;
using Meziantou.Framework;
using Rasm.Traversals;
using Rasm.Unicode;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextAlignment {
    Auto,
    Left,
    Center,
    Right,
    End,
    Justified,
    JustifiedAll,
}

public sealed record ParagraphStyle {
    public TextAlignment Alignment { get; init; }
    public Option<UnicodeLineBreakStrictness> LineBreakStrictness { get; init; }
    public UnicodeWordBreakBehavior WordBreak { get; init; } = UnicodeWordBreakBehavior.Normal;

    public Option<float> KashidaShare { get; init => field = value.Map(static share => float.MinNumber(1f, float.MaxNumber(0f, share))); }
    public float SpaceStretch { get; init => field = float.MaxNumber(0f, value); } = 0.5f;
    public float MinimumKashidaEm { get; init => field = float.MaxNumber(0f, value); } = 0.25f;

    public Option<int> MaxLines { get; init; }
    public Option<float> MaxHeight { get; init; }
    public float Truncation { get; init => field = float.MinNumber(1f, float.MaxNumber(0f, value)); } = 1f;
}

internal sealed class Paragraph {
    private sealed record Chunk(int Start, int End, Seq<GlyphRun> Runs, (float Baseline, float Height) FallbackMetrics, bool HardBreak = false) {
        internal float Width { get; } = TextRuns.Width(Runs);

        internal (float Baseline, float Height) Metrics { get; } = Runs.Fold(FallbackMetrics,
            static (size, run) => GlyphRun.Extent(run.Metrics, run.Style.LineHeight, run.Rise, size));
    }

    private const string Ellipsis = "…";

    private readonly CasedText _text;
    private readonly Seq<(int Start, int Length, ResolvedStyle Style)> _styles;
    private readonly ResolvedStyle _style;
    private readonly Bidi _bidi;
    private readonly GlyphRun[] _runs;
    private readonly int[] _ends;
    private readonly Lazy<(int[] Ends, int[] Measures, int[] Limits, double[] Reaches)> _breaks;
    private readonly Lazy<double[]> _reach;
    private readonly Lazy<Seq<int>> _words;
    private readonly Lazy<Seq<int>> _graphemes;
    private readonly Lazy<int[]> _shownGraphemes;
    private readonly Lazy<(GlyphRun Left, GlyphRun Right)> _marks;
    private readonly Lazy<float> _minContent;
    private readonly Lazy<TextLayout> _natural;
    private readonly Seq<Chunk> _unbroken;
    private volatile TextLayout? _latest;

    internal FontCatalog Fonts { get; }
    internal Seq<TextRun> Runs { get; }
    internal TextStyle TextStyle { get; }
    internal CultureInfo Culture { get; }
    internal ParagraphStyle Style { get; }
    internal (float Baseline, float Height) EmptyLineMetrics { get; }
    internal float CapHeight { get; }

    internal Paragraph(FontCatalog fonts, Seq<TextRun> runs, TextStyle textStyle, CultureInfo culture, ParagraphStyle style) {
        (Fonts, Runs, TextStyle, Culture, Style) = (fonts, runs, textStyle, culture, style);
        _style = ResolvedStyle.Of(fonts, textStyle);
        Seq<(string Text, ResolvedStyle Style)> written = runs.Map((run, index) => (run.Text,
            Style: run.TextStyle.Map(stated => ResolvedStyle.Of(fonts, stated)).IfNone(_style) with { Language = run.Language, Group = run.Group, Source = index }))
            .Filter(static run => run.Text.Length > 0).Strict();
        _text = CasedText.Of(written.Map(run => (run.Text, run.Style.Case, run.Style.Language.IfNone(culture))));
        _styles = written.Offsets(0, static (offset, run) => offset + run.Text.Length, (run, start) =>
            (start, run.Text.Length, run.Style with { Tab = run.Style.Stated.Masks ? None : run.Style.Tab | _style.Tab })).Strict();
        Seq<(int Start, int Length, ResolvedStyle Style)> shown = (from run in _styles
                                                                   let start = ToDisplay(run.Start)
                                                                   select (start, ToDisplay(run.Start + run.Length) - start, run.Style)).Strict();
        _bidi = Directed(DisplayText, _style.Direction, shown);
        _words = new(() => TextBoundaries.Words(Text));
        _graphemes = new(() => TextBoundaries.Graphemes(Text));
        _shownGraphemes = new(() => [.. GraphemeBoundaries.Map(_text.ToShown).AsEnumerable().Distinct()]);
        SKTypeface primary = fonts.Typeface(_style);
        SKFontMetrics metrics = fonts.HarfBuzzFont(primary).Metrics(primary, _style.FontSize);
        (float baseline, float height) = GlyphRun.Extent(metrics, _style.LineHeight);
        EmptyLineMetrics = (baseline, float.Max(_style.FontSize, height));
        CapHeight = metrics.CapHeight;
        Seq<int> hardStops = TextBoundaries.HardStops(DisplayText);
        _runs = [.. Stopped(TextRuns.Itemize(fonts, DisplayText, shown, _bidi, culture), hardStops)];
        _ends = System.Array.ConvertAll(_runs, static run => run.End);
        _reach = new(() => {
            double[] reach = new double[DisplayText.Length + 1];
            double total = 0;
            foreach (GlyphRun run in _runs) {
                for (int offset = 0; offset < run.Length; offset++)
                    reach[run.Start + offset] = total + run.AdvanceTo(run.Start + offset);
                total += run.Width;
            }

            reach[DisplayText.Length] = total;
            return reach;
        });
        _breaks = new(() => Breaks(hardStops));
        _marks = new(() => (Mark(TextDirection.LeftToRight), Mark(TextDirection.RightToLeft)));
        _minContent = new(() => SingleLine ? float.Min(At(float.PositiveInfinity).Size.Width, _marks.Value.Left.Width)
            : _breaks.Value.Ends.Prepend(0).Zip(_breaks.Value.Measures, (first, measure) => Ranged(first, measure, measure).Width).DefaultIfEmpty().Max());
        _unbroken = DisplayText.Length is 0 ? [] : 0.Cons(hardStops).Zip(hardStops, (first, end) => Ranged(first, end, Measured(end, first)));
        _natural = new(() => Flowed(float.PositiveInfinity));
    }

    internal string Text => _text.Written;
    internal string DisplayText => _text.Shown;
    internal Seq<int> WordBoundaries => _words.Value;
    internal Seq<int> GraphemeBoundaries => _graphemes.Value;
    internal ReadOnlySpan<int> DisplayBoundaries => _shownGraphemes.Value;
    internal float MinContentWidth => Fonts.Read(_minContent);
    private bool SingleLine => Style.MaxLines.Exists(static max => max is 1);

    internal float LeanAt(int offset)
        => (Style.Alignment, DirectionAt(offset)) switch {
            (TextAlignment.Center, _) => 0.5f,
            (TextAlignment.Right, _) or (TextAlignment.End, TextDirection.LeftToRight)
                or (TextAlignment.Auto or TextAlignment.Justified or TextAlignment.JustifiedAll, TextDirection.RightToLeft) => 1f,
            _ => 0f,
        };

    internal TextDirection DirectionAt(int offset) => _bidi.ParagraphDirection(offset);

    internal Option<int> GroupAt(int offset)
        => _styles.Find(run => offset >= run.Start && offset < run.Start + run.Length).Bind(static run => run.Style.Group);

    internal int ToDisplay(int sourceOffset) => _text.ToShown(sourceOffset);
    internal int ToSource(int displayOffset) => _text.ToWritten(displayOffset);

    // --- [RUNS]

    private Bidi Directed(string text, TextDirection direction, Seq<(int Start, int Length, ResolvedStyle Style)> styles)
        => new(text, Culture, direction, toSeq(styles
            .Filter(run => run.Style.Direction is not TextDirection.Auto && run.Style.Direction != direction).AsEnumerable()
            .Segment(static (run, before, _) => run.Start != before.Start + before.Length || run.Style.Direction != before.Style.Direction || run.Style.Group != before.Style.Group)
            .Select(static joined => (joined[0].Start, joined[^1].Start + joined[^1].Length, joined[0].Style.Direction))).Strict());

    private static Seq<GlyphRun> Stopped(Seq<GlyphRun> runs, Seq<int> breaks = default)
        => runs.Exists(static run => run.IsTab)
            ? runs.Fold((Pen: 0f, Set: Seq<GlyphRun>()), (line, run) => {
                GlyphRun placed = run.IsTab ? run.Tabbed(ToStop(run.Style, line.Pen), run.BidiLevel, run.Kind) : run;
                int next = breaks.AsSpan().UpperBound(run.End);
                float pen = next > 0 && breaks[next - 1] > run.Start ? -placed.AdvanceTo(breaks[next - 1]) : line.Pen;
                return (pen + placed.Width, line.Set.Add(placed));
            }).Set
            : runs;

    private static float ToStop(ResolvedStyle style, float pen)
        => style.Tab.Map(tab => (MathF.Floor((pen / tab.Column + 0.5f) / tab.Columns) + 1f) * tab.Columns * tab.Column - pen).IfNone(0f);

    private GlyphRun Reshaped(GlyphRun run, string context, int contextOffset, int start, int length, byte level, RunKind kind)
        => run.IsTab ? run.Tabbed(run.Width, level, kind)
            : TextRuns.Shaped(Fonts, context, contextOffset, start, length, run.Style, run.Typeface, level, Culture, kind);

    // --- [LINES]

    internal TextLayout At(float width)
        => !float.IsFinite(width) ? Fonts.Read(_natural)
            : _latest is { } held && held.Width.CompareTo(width) is 0 ? held
            : _latest = Flowed(width);

    private TextLayout Flowed(float width) {
        using FontCatalog.Scope scope = Fonts.Borrow();
        float available = float.Max(0f, width);
        int most = Style.MaxLines.IfNone(int.MaxValue);
        Seq<Chunk> flowed = (_unbroken.Take(most).ForAll(chunk => chunk.Width <= available)
            ? _unbroken
            : toSeq(SuperEnumerable.Generate(Broken(0, available), chunk => Broken(chunk.End, available)).TakeUntil(chunk => chunk.End >= DisplayText.Length))).Take(most);
        Seq<Chunk> withTrailing = flowed.Count < most && flowed.Last.Exists(last => last.End == DisplayText.Length && last.HardBreak)
            ? flowed.Add(new Chunk(DisplayText.Length, DisplayText.Length, [], EmptyLineMetrics))
            : flowed;
        Seq<Chunk> chunks = Style.MaxHeight.Map(max => withTrailing.Offsets(0f, static (top, chunk) => top
            + chunk.Metrics.Height, static (chunk, top) => (Chunk: chunk, Bottom: top + chunk.Metrics.Height))
            .TakeWhile(held => held.Bottom <= max).Map(static held => held.Chunk)).IfNone(withTrailing).Strict();
        bool clipped = chunks.Last.Map(static chunk => chunk.End).IfNone(0) < DisplayText.Length || (SingleLine && chunks.Exists(chunk => chunk.Width > available));
        Seq<Chunk> plans = clipped ? Elided(chunks, available) : chunks;
        float box = float.IsFinite(available) ? available : plans.Map(static plan => plan.Width).DefaultIfEmpty().Max();
        Seq<TextLine> lines = plans.Offsets(0f, static (top, plan) => top + plan.Metrics.Height, (plan, top) => Positioned(plan, top, box)).Strict();
        return new TextLayout(this, width, lines, clipped || plans.Exists(plan => plan.Width > available));
    }

    private Chunk Broken(int first, float available) {
        (int[] ends, int[] measures, int[] limits, double[] reaches) = _breaks.Value;
        double space = _reach.Value[first] + available;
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
        int fitting = stops.UpperBound(_reach.Value.UpperBound(space) - 1);
        for (int index = int.Min(fitting, stops.Length - 1); index > 0; index--)
            if (Ranged(first, stops[index], stops[index]) is var candidate && candidate.Width <= available)
                return candidate;
        return Ranged(first, stops[0], stops[0]);
    }

    private TextLine Positioned(Chunk broken, float top, float box) {
        bool filled = Style.Alignment is TextAlignment.JustifiedAll
            || (Style.Alignment is TextAlignment.Justified && !broken.HardBreak && broken.End < DisplayText.Length);
        Chunk plan = filled && broken.Width < box && !broken.Runs.Exists(static run => run.Kind is RunKind.Ellipsis)
            ? new Chunk(broken.Start, broken.End, Justification.Widened(broken.Runs, DisplayText, box - broken.Width, Style), broken.Metrics, broken.HardBreak)
            : broken;
        bool rtl = DirectionAt(plan.Start) is TextDirection.RightToLeft;
        Seq<(int Order, GlyphRun Run)> visual = VisualOrder.Of(plan.Runs.Map(static (run, order) => (Order: order, Run: run)), static held => held.Run.BidiLevel);
        float hanging = rtl ? plan.Runs.Filter(static run => run.Kind is RunKind.TrailingWhitespace).Sum(static run => run.Width) : 0f;
        float left = LeanAt(plan.Start) * (box - plan.Width) - hanging;
        double x = left;
        (GlyphRun Run, float X)[] positions = new (GlyphRun, float)[plan.Runs.Count];
        foreach ((int index, GlyphRun run) in visual) {
            positions[index] = (run, (float)x);
            x += run.Width;
        }

        int contentEnd = plan.End;
        while (plan.HardBreak && contentEnd > plan.Start && EndsWithHardBreak(contentEnd))
            contentEnd--;
        return new TextLine(toSeq(positions), plan.Start, plan.End, contentEnd) {
            Range = (ToSource(plan.Start), ToSource(contentEnd)),
            Bounds = new SKRect(left, top, (float)x, top + plan.Metrics.Height),
            Width = plan.Width,
            Baseline = top + plan.Metrics.Baseline,
            HardBreak = plan.HardBreak,
        };
    }

    // --- [BREAKS]

    private (int[] Ends, int[] Measures, int[] Limits, double[] Reaches) Breaks(Seq<int> hardStops) {
        int[] ends = [.. TextBoundaries.Lines(DisplayText, Culture, Style.LineBreakStrictness, Style.WordBreak).Skip(1)
            .Filter(end => DisplayBoundaries.BinarySearch(end) >= 0).AsEnumerable().Union(hardStops).Order()];
        int[] measures = [.. ends.Prepend(0).Zip(ends, (floor, end) => Measured(end, floor))];
        return (ends, measures,
            [.. Enumerable.Range(0, ends.Length).ScanRight((index, limit) => EndsWithHardBreak(ends[index]) ? index : limit)],
            System.Array.ConvertAll(measures, measure => _reach.Value[measure]));
    }

    private bool EndsWithHardBreak(int end) => end > 0 && TextBoundaries.IsHardBreak(DisplayText, end - 1);

    private int Measured(int end, int floor) {
        int cursor = end;
        while (cursor > floor) {
            _ = Rune.DecodeLastFromUtf16(DisplayText.AsSpan(floor..cursor), out Rune previous, out int length);
            if (UnicodeProperties.GetLineBreakClass(previous.Value) is not UnicodeLineBreakClass.Space && !EndsWithHardBreak(cursor)
                && !(previous.Value is '\t' && _runs[_ends.UpperBound(cursor - 1)].IsTab))
                break;
            cursor -= length;
        }

        return cursor;
    }

    private Chunk Ranged(int first, int last, int measure) {
        bool hyphenated = first < last && last < DisplayText.Length && DisplayText[last - 1] is '\u00ad';
        Bidi line = _bidi.Line(first, last);
        Lazy<string> lineText = new(() => hyphenated ? $"{DisplayText.AsSpan(first, last - first - 1)}-" : DisplayText[first..last]);
        Seq<GlyphRun> built = toSeq(
            from run in _runs.Skip(_ends.UpperBound(first)).TakeWhile(run => run.Start < last)
            let start = int.Max(first, run.Start)
            let stop = int.Min(last, run.End)
            let cut = int.Clamp(measure, start, stop)
            from piece in new[] { (Start: start, End: cut, Kind: RunKind.Normal), (Start: cut, End: stop, Kind: RunKind.TrailingWhitespace) }
            where piece.Start < piece.End
            from segment in line.Runs(piece.Start, piece.End)
            let joinsLine = (segment.Start == first && first > 0 && run.Start == first && !EndsWithHardBreak(first))
                || (segment.End == last && last < DisplayText.Length && run.End == last && !EndsWithHardBreak(last))
            select !joinsLine && !(hyphenated && segment.End == last) && segment.Level == run.BidiLevel && run.Cuts(segment.Start) && run.Cuts(segment.End)
                ? run.Slice(segment.Start, segment.End, piece.Kind)
                : Reshaped(run, lineText.Value, segment.Start - first, segment.Start, segment.End - segment.Start, segment.Level, piece.Kind)).Strict();
        return new Chunk(first, last, Stopped(built), EmptyLineMetrics, EndsWithHardBreak(last));
    }

    // --- [ELISION]

    private GlyphRun Mark(TextDirection direction) {
        ResolvedStyle plain = _style with { Stated = TextStyle with { Variant = None, Replacement = None, Case = None } };
        return TextRuns.Itemize(Fonts, Ellipsis, [(0, Ellipsis.Length, plain)], new Bidi(Ellipsis, Culture, direction), Culture, RunKind.Ellipsis)[0];
    }

    private Seq<Chunk> Elided(Seq<Chunk> chunks, float available)
        => chunks.Offsets(0f, static (y, chunk) => y + chunk.Metrics.Height, static (chunk, y) => (Chunk: chunk, Y: y)).Rev()
            .Map((held, index) => (Keep: chunks.Count - index - 1, Last: Elided(held.Chunk, available), held.Y))
            .Find(held => Style.MaxHeight.ForAll(max => held.Y + held.Last.Metrics.Height <= max))
            .Map(held => chunks.Take(held.Keep).Add(held.Last).Strict()).IfNone([]);

    private Chunk Elided(Chunk chunk, float available) {
        int end = SingleLine ? _unbroken.Head.Map(static first => first.End).IfNone(chunk.End) : chunk.End;
        int contentEnd = Measured(end, chunk.Start);
        TextDirection direction = DirectionAt(chunk.Start);
        GlyphRun marker = direction is TextDirection.RightToLeft ? _marks.Value.Right : _marks.Value.Left;
        float budget = available - marker.Width;
        double headBudget = SingleLine ? budget * Style.Truncation : budget;
        int[] stops = DisplayBoundaries[DisplayBoundaries.UpperBound(chunk.Start - 1)..DisplayBoundaries.UpperBound(contentEnd)].ToArray();
        double[] reach = _reach.Value;
        double[] widths = System.Array.ConvertAll(stops, stop => reach[stop] - reach[chunk.Start]);
        int head = int.Max(0, widths.UpperBound(headBudget) - 1);
        int tail = Sequences.LowerBound(head, widths.Length - 1, index => widths[^1] - widths[index] <= budget - widths[head]);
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
        Bidi directions = Directed(displayed, direction, pieces.Map(static piece => (piece.Offset, piece.Length, piece.Run.Style)));
        return Stopped(toSeq(from piece in pieces
                             from segment in directions.Runs(piece.Offset, piece.Offset + piece.Length)
                             select Reshaped(piece.Run, displayed, segment.Start, piece.Start + segment.Start - piece.Offset, segment.End - segment.Start,
                                 segment.Level, piece.Run.Kind)).Strict());

        Seq<(GlyphRun Run, int Start, int Length, int Offset)> Sections((int Start, int End) range, int offset = 0)
            => toSeq(from run in _runs.Skip(_ends.UpperBound(range.Start)).TakeWhile(run => run.Start < range.End)
                     let start = int.Max(run.Start, range.Start)
                     select (run, start, int.Min(run.End, range.End) - start, offset + start - range.Start));
    }
}
