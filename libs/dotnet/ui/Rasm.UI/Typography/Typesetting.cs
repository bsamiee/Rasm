using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Unicode;
using HarfBuzzSharp;
using ICU4N;
using ICU4N.Globalization;
using ICU4N.Text;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit;
using Topten.RichTextKit.Utils;

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class Typeset(Paragraph paragraph, float width, Seq<Typeset.Line> lines, bool truncated) {
    private readonly Lazy<SKRect> _bounds = new(() => Typesetting.Bounds(paragraph, lines));
    private readonly Lazy<Option<float>> _capHeight = new(() =>
        from run in lines.Bind(static line => line.Runs).Head
        from units in Typesetting.Position(paragraph.Shaping.HarfBuzzFont(run.Run.Typeface), OpenTypeMetricsTag.CapHeight)
        select units * Typesetting.PerUnit(run.Run.Typeface, run.Run.FontSize));

    internal Paragraph Paragraph => paragraph;
    internal View.Text Text => paragraph.Text;
    internal TextStyle Style => paragraph.Style;
    internal TextBlock Source => paragraph.Source;
    internal float Width => width;
    internal Seq<Line> Lines => lines;
    internal bool Truncated => truncated;
    internal SKSize Size { get; } = new(lines.Fold(0f, static (widest, line) => float.MaxNumber(widest, line.Width)), lines.Last.Map(static line => line.Y + line.Metrics.Height).IfNone(0f));
    internal Map<int, Seq<(Slice<int> Text, SKRect Bounds)>> Parts { get; } = (
        from line in lines
        from held in line.Runs
        where held.Run.Kind is FontRunKind.Normal
        from head in held.Run.Style.Span.ToSeq()
        select (Head: head, Laid: (held.Run.Text, Bounds: SKRect.Create(held.X, line.Y, held.Run.Width, line.Metrics.Height))))
        .Fold(Map<int, Seq<(Slice<int> Text, SKRect Bounds)>>(), static (parts, run) => parts.AddOrUpdate(run.Head, Some: laid => laid.Add(run.Laid), None: () => [run.Laid]));

    internal SKRect Overhang {
        get {
            SKRect bounds = _bounds.Value;
            return new(float.Max(0f, -bounds.Left), float.Max(0f, -bounds.Top), float.Max(0f, bounds.Right - Size.Width), float.Max(0f, bounds.Bottom - Size.Height));
        }
    }

    internal Option<float> At(Baseline baseline)
        => from line in Lines.Skip(baseline.Line.GetOffset(Lines.Count)).Head
           from rise in baseline.Rise == Fraction.MinValue ? Some(0f) : _capHeight.Value.Map(cap => cap * (float)baseline.Rise)
           select line.Y + line.Metrics.Baseline - rise;

    internal Option<int> PartAt(SKPoint local)
        => from _ in Some(unit).Filter(_ => !Parts.IsEmpty)
           let over = HitTest(local).OverCodePointIndex
           where over >= 0
           from head in ((TextStyle)Source.GetStyleAtOffset(over + 1)).Span
           select head;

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

    internal sealed record Run(Slice<int> Text, TextStyle Style, SKTypeface Typeface, TextDirection Direction, ReadOnlyMemory<ushort> Glyphs, ReadOnlyMemory<SKPoint> Positions, ReadOnlyMemory<int> Clusters, ReadOnlyMemory<float> Carets, ReadOnlyMemory<int> Unsafe, SKFontMetrics Metrics, float Em = 1f, float Rise = 0f, FontRunKind Kind = FontRunKind.Normal) {
        private static readonly Comparer<int> s_descending = Comparer<int>.Create(static (first, second) => second.CompareTo(first));
        private Comparer<int> Order => Direction is TextDirection.RTL ? s_descending : Comparer<int>.Default;
        internal int End => Text.Start + Text.Length;
        internal float Width => Advance(Text.Start, End);
        internal float Origin => Direction is TextDirection.RTL ? Carets.Span[^1] : Carets.Span[0];
        internal float FontSize => Style.FontSize * Em;
        internal Seq<int> Stops => toSeq(MemoryMarshal.ToEnumerable(Clusters).Append(Text.Start).Append(End).Distinct().Order());

        public bool Equals([NotNullWhen(true)] Run? other) => other is not null && Glyphs.Equals(other.Glyphs) && Positions.Equals(other.Positions);

        public override int GetHashCode() => HashCode.Combine(Glyphs, Positions);

        internal float Caret(int index) => Carets.Span[index - Text.Start] - Origin;

        internal float Advance(int first, int last) => Direction is TextDirection.RTL ? Carets.Span[first - Text.Start] - Carets.Span[last - Text.Start] : Carets.Span[last - Text.Start] - Carets.Span[first - Text.Start];

        internal bool Cuts(int point) => point == Text.Start || point == End || (Clusters.Span.BinarySearch(point, Order) >= 0 && Unsafe.Span.BinarySearch(point, Order) < 0);

        internal Run Slice(int start, int end, FontRunKind kind) {
            System.Range glyphs = Direction is TextDirection.RTL ? Bound(end)..Bound(start) : Bound(start)..Bound(end);
            return start == Text.Start && end == End
                ? Kind == kind ? this : this with { Kind = kind }
                : this with { Text = Text.SubSlice(start - Text.Start, end - start), Glyphs = Glyphs[glyphs], Positions = Positions[glyphs], Clusters = Clusters[glyphs], Carets = Carets.Slice(start - Text.Start, end - start + 1), Kind = kind };

            int Bound(int point) => (Clusters.Span.BinarySearch(point, Order), Direction) switch {
                ( < 0 and var index, _) => ~index,
                (var index, TextDirection.RTL) => Clusters.Span[index..].IndexOfAnyExcept(point) switch { < 0 => Clusters.Length, var after => index + after },
                (var index, _) => Clusters.Span[..index].LastIndexOfAnyExcept(point) + 1,
            };
        }
    }

    internal sealed record Line(Seq<(Run Run, float X)> Runs, int End, float Y) {
        internal float Width { get; } = Typesetting.Width(Runs.Map(static held => held.Run));
        internal (float Baseline, float Height) Metrics { get; } = Measure(Runs.Map(static held => held.Run));

        internal HitTestResult HitTest(float x) {
            (Run last, float lastX) = Runs[^1];
            bool broken = last is { Kind: FontRunKind.TrailingWhitespace or FontRunKind.Ellipsis, Text: [.., '\n' or 0x2029] } && (last.Direction is TextDirection.LTR ? x >= lastX + last.Width : x < lastX);
            return broken ? HitTestResult.None with { ClosestCodePointIndex = last.End - 1 } : (Over(x) | Beside(x)).Map(hit =>
                new HitTestResult { ClosestCodePointIndex = hit.Index, OverCodePointIndex = hit.Over, AltCaretPosition = hit.Index == End }).IfNone(HitTestResult.None);
        }

        private Option<(int Index, int Over)> Over(float x)
            => from held in Runs.Find(held => held.Run.Kind is not FontRunKind.Ellipsis && x >= held.X && x < held.X + held.Run.Width)
               let stops = held.Run.Stops
               from cluster in stops.Zip(stops.Tail).Map(pair => (Start: pair.First, End: pair.Second, X1: held.X + held.Run.Caret(pair.First), X2: held.X + held.Run.Caret(pair.Second)))
                   .Find(cluster => x >= float.Min(cluster.X1, cluster.X2) && x < float.Max(cluster.X1, cluster.X2))
               let leads = x < float.Lerp(cluster.X1, cluster.X2, 0.5f) == held.Run.Direction is TextDirection.LTR
               select (leads || held.Run.Text[cluster.Start - held.Run.Text.Start] is '\n' ? cluster.Start : cluster.End, cluster.Start);

        private Option<(int Index, int Over)> Beside(float x)
            => Runs.Filter(static held => held.Run.Kind is not FontRunKind.Ellipsis)
                .Map(held => (Index: x < held.X == held.Run.Direction is TextDirection.LTR ? held.Run.Text.Start : held.Run.End, X: x < held.X ? held.X : held.X + held.Run.Width))
                .AsEnumerable().OrderBy(edge => MathF.Abs(edge.X - x)).AsIterable().Head.Map(static edge => (edge.Index, -1));

        internal static (float Baseline, float Height) Measure(IEnumerable<Run> runs) {
            (float baseline, float descent) = runs.Aggregate((Baseline: 0f, Descent: 0f), static (held, run) => {
                float leading = (((run.Metrics.Descent - run.Metrics.Ascent) * (run.Style.LineHeight - 1f)) + run.Metrics.Leading) / 2f;
                return (float.MaxNumber(held.Baseline, -run.Metrics.Ascent + run.Rise + leading), float.MaxNumber(held.Descent, run.Metrics.Descent - run.Rise + leading));
            });
            return (baseline, baseline + descent);
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Paragraph {

    // --- [STATE]

    private static readonly IComparer<float> s_afterReach = Comparer<float>.Create(static (held, sought) => held <= sought ? -1 : 1);
    private static readonly IComparer<int> s_afterPoint = Comparer<int>.Create(static (held, sought) => held <= sought ? -1 : 1);
    private static readonly int[] s_mandatory = ['\n', '\v', '\f', '\r', 0x85, 0x2028, 0x2029];
    private readonly CultureInfo _culture;
    private readonly Slice<int> _context;
    private readonly Seq<Typeset.Run> _runs;
    private readonly Lazy<(int[] Ends, int[] Measures, int[] Limits, float[] Reaches)> _breaks;
    private readonly Lazy<float[]> _reach;
    private readonly Lazy<Typeset.Run> _mark;
    private readonly Lazy<float> _minContent;
    private readonly Seq<Chunk> _unbroken;

    internal Paragraph(Shaping shaping, View.Text text, Cascade cascade, TextStyle style, CultureInfo culture) {
        (Shaping, Text, Style, _culture) = (shaping, text, style, culture);
        Source = new TextBlock { FontMapper = shaping.Mapper, BaseDirection = culture.TextInfo.IsRightToLeft ? TextDirection.RTL : TextDirection.LTR };
        Typesetting.Faced(shaping, text, cascade, style, culture).Iter(run => Source.AddText(run.Text, run.Style));
        _context = Source.CodePoints.AsSlice();
        _runs = Typesetting.Itemized(shaping, Source)
            .Map(run => Typesetting.Shaped(shaping, run.Text, _context, run.Text.Start - _context.Start, run.Style, shaping.Instance(run.Typeface, run.Style), run.Direction, culture)).Strict();
        _reach = new(() => [.. _runs.Zip(_runs.Scan(0f, static (reach, run) => reach + run.Width))
            .Bind(static held => toSeq(Enumerable.Range(held.First.Text.Start, held.First.Text.Length).Select(point => held.Second + held.First.Advance(held.First.Text.Start, point)))), _runs.Fold(0f, static (reach, run) => reach + run.Width)]);
        _breaks = new(Breaks);
        _mark = new(Mark);
        _minContent = new(() => SingleLine ? _mark.Value.Width
            : toSeq(_breaks.Value.Ends.Prepend(0).Zip(_breaks.Value.Measures)).Fold(0f, (widest, segment) => float.MaxNumber(widest, Typesetting.Width(Ranged(segment.First, segment.Second, segment.Second)))));
        _unbroken = Source.Length is 0 ? []
            : _context.AsSpan().ContainsAny(s_mandatory) ? Wrapped(float.PositiveInfinity)
            : [new Chunk(0, Source.Length, Ranged(0, Source.Length, Measured(Source.Length, 0)))];
        Selection = from range in text.Selected
                    let selection = cascade.Resolve(StyleRole.Selection, [])
                    from fill in selection.Solid
                    from color in cascade.Theme.Color(fill, selection)
                    select (range, color);
    }

    internal Shaping Shaping { get; }
    internal View.Text Text { get; }
    internal TextStyle Style { get; }
    internal TextBlock Source { get; }
    internal Option<(TextRange Range, SKColorF Color)> Selection { get; }
    internal float MinContent => _minContent.Value;
    internal float Lean => Typesetting.Alignment(Text.Alignment, Source.BaseDirection);
    private bool SingleLine => Text.MaxLines.Exists(static max => max is 1);

    // --- [LINES]

    private sealed record Chunk(int Start, int End, Seq<Typeset.Run> Runs) {
        internal float Width { get; } = Typesetting.Width(Runs);
        internal float Height { get; } = Typeset.Line.Measure(Runs).Height;
    }

    internal Typeset At(float width) {
        float available = float.IsFinite(width) ? width : float.PositiveInfinity;
        int most = Text.MaxLines.IfNone(int.MaxValue);
        Seq<Chunk> flowed = (_unbroken.Take(most).ForAll(chunk => chunk.Width <= available) ? _unbroken : Wrapped(available)).Take(most);
        Seq<Chunk> chunks = Text.MaxHeight.Map(max => toSeq(flowed.Zip(flowed.Scan(0f, static (top, chunk) => top + chunk.Height)).TakeWhile(held => held.Second + held.First.Height <= max).Select(static held => held.First))).IfNone(flowed).Strict();
        bool clipped = chunks.Last.Map(static chunk => chunk.End).IfNone(0) < Source.Length || (SingleLine && chunks.Exists(chunk => chunk.Width > available));
        Seq<Chunk> plans = clipped ? Elided(chunks, available) : chunks;
        float box = float.IsFinite(available) ? available : plans.Fold(0f, static (widest, plan) => float.MaxNumber(widest, plan.Width));
        Seq<Typeset.Line> lines = plans.Zip(plans.Scan(0f, static (top, plan) => top + plan.Height)).Map(held => Positioned(held.First, held.Second, box)).Strict();
        return new Typeset(this, width, lines, clipped || plans.Exists(plan => plan.Width > available));
    }

    private Seq<Chunk> Wrapped(float available) => toSeq(LanguageExt.List.unfold(0, Option<(Chunk, int)> (first) => first < Source.Length ? Some((Broken(first, available), 0)).Map(static held => (held.Item1, held.Item1.End)) : None));

    private Chunk Broken(int first, float available) {
        (int[] ends, int[] measures, int[] limits, float[] reaches) = _breaks.Value;
        float space = _reach.Value[first] + available + Style.FontSize;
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
        float origin = (Lean * (box - plan.Width)) - (rtl ? plan.Runs.Filter(static run => run.Kind is FontRunKind.TrailingWhitespace).Fold(0f, static (sum, run) => sum + run.Width) : 0f);
        Seq<(TextDirection Direction, Seq<Typeset.Run> Runs, float Width)> groups = toSeq(plan.Runs.AsEnumerable().GroupAdjacent(static run => run.Direction,
            static (direction, members) => (direction, toSeq(members), members.Sum(static run => run.Width)))).Strict();
        float extent = groups.Fold(0f, static (sum, directional) => sum + directional.Width);
        return new Typeset.Line((
            from directional in groups.Zip(groups.Scan(0f, static (sum, directional) => sum + directional.Width))
            let left = origin + (rtl ? extent - directional.Second - directional.First.Width : directional.Second)
            from held in directional.First.Runs.Zip(directional.First.Runs.Scan(0f, static (sum, run) => sum + run.Width))
            select (held.First, left + (directional.First.Direction is TextDirection.LTR ? held.Second : directional.First.Width - held.Second - held.First.Width))).Strict(), plan.End, top);
    }

    // --- [BREAKS]

    private (int[] Ends, int[] Measures, int[] Limits, float[] Reaches) Breaks() {
        BreakIterator iterator = Shaping.LineBreaks(_culture);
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
                    : Typesetting.Shaped(Shaping, _context.SubSlice(piece.Begin, piece.End - piece.Begin), line, piece.Begin - first, run.Style, run.Typeface, direction, _culture, piece.Kind)).Strict();
    }

    // --- [ELISION]

    private Typeset.Run Mark() {
        Slice<int> points = new(Utf32Utils.ToUtf32("…"));
        TextStyle plain = Style with { Span = None, Variant = None };
        SKTypeface face = FontFallback.GetFontRuns(points, Shaping.Mapper.TypefaceFromStyle(plain, ignoreFontVariants: true)).First().Typeface;
        return Typesetting.Shaped(Shaping, points, points, 0, plain, Shaping.Instance(face, plain), Source.BaseDirection, _culture, FontRunKind.Ellipsis);
    }

    private Seq<Chunk> Elided(Seq<Chunk> chunks, float available)
        => toSeq(Enumerable.Range(1, chunks.Count)).Rev()
            .Map(count => (Kept: chunks.Take(count - 1), Last: Elided(chunks[count - 1], available)))
            .Find(held => Text.MaxHeight.ForAll(max => held.Kept.Fold(held.Last.Height, static (height, chunk) => height + chunk.Height) <= max))
            .Map(static held => held.Kept.Add(held.Last).Strict()).IfNone([]);

    private Chunk Elided(Chunk chunk, float available) {
        int end = SingleLine ? _breaks.Value.Ends[_breaks.Value.Limits[0]] : chunk.End;
        Seq<Typeset.Run> entries = Ranged(chunk.Start, end, Measured(end, chunk.Start)).Filter(static run => run.Kind is not FontRunKind.TrailingWhitespace).Strict();
        Typeset.Run marker = _mark.Value;
        float budget = float.Max(0f, available - marker.Width);
        float headBudget = SingleLine ? budget * (float)Text.Truncation : budget;
        float total = entries.Fold(0f, static (sum, run) => sum + run.Width);
        Seq<(int At, float Prefix)> stops = toSeq(entries.Zip(entries.Scan(0f, static (sum, run) => sum + run.Width))
            .Bind(static held => held.First.Stops.Map(stop => (At: stop, Prefix: held.Second + held.First.Advance(held.First.Text.Start, stop)))).DistinctBy(static stop => stop.At).OrderBy(static stop => stop.At)).Strict();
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
        TextBlock display = new() { FontMapper = Shaping.Mapper, BaseDirection = Source.BaseDirection };
        parts.Iter(run => display.AddText(run.Text, run.Style));
        Slice<int> displayed = display.CodePoints.AsSlice();
        return (from piece in parts.Zip(parts.Scan(0, static (offset, run) => offset + run.Text.Length))
                from run in Typesetting.Itemized(Shaping, display)
                let begin = int.Max(piece.Second, run.Text.Start)
                let end = int.Min(piece.Second + piece.First.Text.Length, run.Text.Start + run.Text.Length)
                where begin < end
                select Typesetting.Shaped(Shaping, piece.First.Text.SubSlice(begin - piece.Second, end - begin), displayed, begin, piece.First.Style, Shaping.Instance(run.Typeface, piece.First.Style), run.Direction, _culture, piece.First.Kind)).Strict();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Typesetting {

    // --- [RESOLUTION]

    private static readonly Style s_plain = new();
    private static readonly HashMap<FontVariant, (Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> s_variants = HashMap(
        (FontVariant.SuperScript, (new Feature(Tag.Parse("sups")), OpenTypeMetricsTag.SuperScriptEmYSize, OpenTypeMetricsTag.SuperScriptEmYOffset, 1f)),
        (FontVariant.SubScript, (new Feature(Tag.Parse("subs")), OpenTypeMetricsTag.SubScriptEmYSize, OpenTypeMetricsTag.SubScriptEmYOffset, -1f)));

    internal static TextStyle Resolve(Shaping shaping, Cascade cascade, RoleStyle style) {
        TextFace face = cascade.Theme.Face.Combine(style.Face);
        TextStyle resolved = new() {
            FontFamily = face.Family.IfNone(s_plain.FontFamily),
            FontSize = cascade.Theme.FontSize * style.Metrics[Metric.FontSize],
            FontWeight = face.Weight.Map(static weight => (int)weight).IfNone(s_plain.FontWeight),
            FontWidth = face.Width.IfNone(s_plain.FontWidth),
            FontItalic = face.Italic.IfNone(s_plain.FontItalic),
            Underline = face.Underline.IfNone(s_plain.Underline),
            StrikeThrough = face.StrikeThrough.IfNone(s_plain.StrikeThrough),
            LineHeight = face.LineHeight.IfNone(s_plain.LineHeight),
            TextColor = Colored(cascade, style),
            BackgroundColor = face.Background.Bind(color => cascade.Theme.Color(color, style)).IfNone(s_plain.BackgroundColor),
            HaloColor = face.Halo.Bind(halo => cascade.Theme.Color(halo.Color, style)).IfNone(s_plain.HaloColor),
            HaloWidth = face.Halo.Map(static halo => halo.Width).IfNone(s_plain.HaloWidth),
            HaloBlur = face.Halo.Map(static halo => halo.Blur).IfNone(s_plain.HaloBlur),
            LetterSpacing = face.LetterSpacing.IfNone(s_plain.LetterSpacing),
            TextDirection = face.Direction.IfNone(s_plain.TextDirection),
            ReplacementCharacter = face.Replacement.IfNone(s_plain.ReplacementCharacter),
            Features = toSeq(face.Features.AsIterable().Select(static feature => new Feature(feature.Key, feature.Value))),
            Variant = face.Variant.Filter(s_variants.ContainsKey),
            Variations = face.Variations,
            Palette = toSeq(face.Palette.AsIterable()).Choose(entry => cascade.Theme.Color(entry.Value, style).Map(color => new SKFontPaletteOverride { Index = entry.Key, Color = (uint)(SKColor)color })),
            Dark = cascade.Theme.States.Contains(StyleState.Dark),
            Stroked = face.Stroked,
        };
        return resolved with {
            Cell = (from primary in Some(shaping.Instance(shaping.Mapper.TypefaceFromStyle(resolved, ignoreFontVariants: false), resolved)).Filter(static primary => primary.IsFixedPitch)
                    let font = shaping.HarfBuzzFont(primary)
                    from zero in font.TryGetGlyph('0', out uint glyph) ? Some(glyph) : None
                    select font.GetHorizontalGlyphAdvance(zero) * PerUnit(primary, resolved.FontSize)).Filter(static width => width > 0f),
        };
    }

    private static SKColorF Colored(Cascade cascade, RoleStyle style)
        => cascade.Theme.Color(style.Text, style).Map(color => cascade.Theme.Legible(style, cascade.Background, color, Tone.Text)).IfNone(SKColors.Transparent);

    private static TextStyle SpanStyle(Shaping shaping, Cascade cascade, TextStyle face, Span span, int head)
        => (span switch {
            { Role.IsNone: true, States.IsEmpty: true } => face,
            _ => Resolve(shaping, cascade, cascade.Resolve(span.Role.IfNone(cascade.Enclosing.Role), span.States.Union(cascade.Enclosing.States))),
        }) with { Language = span.Language, Span = span.Part.Map(_ => head) };

    // --- [RUNS]

    private const int TextPresentation = 0xFE0E;
    private const int EmojiPresentation = 0xFE0F;
    private const char FirstEmoji = '\u231A';
    private const int FirstRightToLeft = 0x0590;
    private const string EmojiScript = "und-Zsye";

    internal static Typeset Set(Shaping shaping, View.Text text, Cascade cascade, TextStyle style, float width, CultureInfo culture) => new Paragraph(shaping, text, cascade, style, culture).At(width);

    internal static Seq<(string Text, TextStyle Style)> Faced(Shaping shaping, View.Text text, Cascade cascade, TextStyle style, CultureInfo culture)
        => text.Placeholder.Filter(_ => text.Edited.IsNone && text.Content.Length is 0).Match(
            Some: placeholder => FaceRuns(shaping, placeholder, style with { TextColor = Colored(cascade, cascade.Resolve(StyleRole.Placeholder, cascade.Enclosing.States)) }, culture),
            None: () => text.Spans.Fold(Seq<(Span Span, int Head)>(), static (held, span) => held.Add((span, held.Last.Filter(prior => span.Part.IsSome && prior.Span.Part == span.Part).Map(static prior => prior.Head).IfNone(held.Count))))
                .Bind(held => FaceRuns(shaping, held.Span.Text, SpanStyle(shaping, cascade, style, held.Span, held.Head), culture)));

    internal static Seq<(Slice<int> Text, TextStyle Style, SKTypeface Typeface, TextDirection Direction)> Itemized(Shaping shaping, TextBlock block)
        => block.BaseDirection is TextDirection.LTR && block.StyleRuns.All(static run => run.Style.TextDirection is TextDirection.Auto) && !Bidirectional(block.CodePoints.AsSlice().AsSpan())
            ? (from run in toSeq(block.StyleRuns)
               from face in toSeq(FontFallback.GetFontRuns(run.CodePoints, shaping.Mapper.TypefaceFromStyle(run.Style, ignoreFontVariants: false), run.Style.ReplacementCharacter))
               select (run.CodePoints.SubSlice(face.Start, face.Length), (TextStyle)run.Style, face.Typeface, TextDirection.LTR)).Strict()
            : toSeq(block.FontRuns).Map(static run => (run.CodePoints, (TextStyle)run.Style, run.Typeface, run.Direction)).Strict();

    private static bool Bidirectional(ReadOnlySpan<int> points)
        => points.ContainsAnyExceptInRange(0, FirstRightToLeft - 1) && points.ToArray().Any(static point => point >= FirstRightToLeft && UChar.GetDirection(point)
            is UCharacterDirection.RightToLeft or UCharacterDirection.RightToLeftArabic or UCharacterDirection.ArabicNumber
            or UCharacterDirection.LeftToRightEmbedding or UCharacterDirection.LeftToRightOverride or UCharacterDirection.RightToLeftEmbedding or UCharacterDirection.RightToLeftOverride or UCharacterDirection.PopDirectionalFormat
            or UCharacterDirection.FirstStrongIsolate or UCharacterDirection.LeftToRightIsolate or UCharacterDirection.RightToLeftIsolate or UCharacterDirection.PopDirectionalIsolate);

    private static Seq<(string Text, TextStyle Style)> FaceRuns(Shaping shaping, string text, TextStyle style, CultureInfo culture) {
        Font primary = shaping.HarfBuzzFont(shaping.Mapper.TypefaceFromStyle(style, ignoreFontVariants: false));
        return !text.AsSpan().ContainsAnyExceptInRange('\0', (char)(FirstEmoji - 1)) && text.EnumerateRunes().All(rune => Covered(primary, rune))
            ? [(text, style)]
            : toSeq(Graphemes(text).GroupAdjacent(segment => Fallback(shaping, text[segment.Start..segment.End], style, primary, culture),
                (face, segments) => (Text: text[segments[0].Start..segments[^1].End], Style: face.Map(fallback => style with { Fallback = fallback }).IfNone(style)))).Strict();
    }

    private static bool Covered(Font font, Rune rune) => Rune.IsControl(rune) || font.TryGetGlyph(rune.Value, out uint _);

    private static Option<SKTypeface> Fallback(Shaping shaping, string grapheme, TextStyle style, Font primary, CultureInfo culture) {
        Seq<Rune> runes = toSeq(grapheme.EnumerateRunes()).Strict();
        Seq<int> points = runes.Map(static rune => rune.Value).Strict();
        return (points.Exists(static point => point is TextPresentation) ? None : Presenting(points)).Map(static point => (Tag: EmojiScript, Point: point))
            .Match(Some: static held => Some(held), None: () => runes.ForAll(rune => Covered(primary, rune)) ? None : points.Head.Map(point => (Tag: style.Language.IfNone(culture).Name, Point: point)))
            .Bind(held => shaping.Covering(style, held.Tag, held.Point));
    }

    private static Option<int> Presenting(Seq<int> points)
        => points.Find(static point => UnicodeInfo.GetCharInfo(point).EmojiProperties is var held && held.HasFlag(EmojiProperties.EmojiPresentation) && !held.HasFlag(EmojiProperties.EmojiComponent))
        | points.Find(static point => point is EmojiPresentation)
        | points.Find(static point => UnicodeInfo.GetCharInfo(point).EmojiProperties.HasFlag(EmojiProperties.EmojiModifier))
        | points.Find(static point => UnicodeInfo.GetCharInfo(point).EmojiProperties.HasFlag(EmojiProperties.EmojiPresentation));

    private static Seq<(int Start, int End)> Graphemes(string text)
        => toSeq(SuperEnumerable.Generate((Start: 0, End: StringInfo.GetNextTextElementLength(text, 0)), prior => (prior.End, prior.End + StringInfo.GetNextTextElementLength(text, prior.End)))
            .TakeWhile(segment => segment.Start < text.Length)).Strict();

    internal static float Width(Seq<Typeset.Run> runs) => runs.Fold(0f, static (sum, run) => run.Kind is FontRunKind.TrailingWhitespace ? sum : sum + run.Width);

    internal static float Alignment(TextAlignment alignment, TextDirection direction) => (alignment, direction) switch {
        (TextAlignment.Center, _) => 0.5f,
        (TextAlignment.Right, _) or (TextAlignment.Auto, TextDirection.RTL) => 1f,
        _ => 0f,
    };

    // --- [SHAPES]

    internal static Typeset.Run Shaped(Shaping shaping, Slice<int> text, Slice<int> context, int offset, TextStyle style, SKTypeface typeface, TextDirection direction, CultureInfo culture, FontRunKind kind = FontRunKind.Normal)
        => style.ReplacementCharacter is '\0' ? Glyphed(shaping, text, context, offset, style, typeface, direction, culture, kind) : Masked(shaping, text, style, typeface, direction, kind);

    private static Typeset.Run Glyphed(Shaping shaping, Slice<int> text, Slice<int> context, int offset, TextStyle style, SKTypeface typeface, TextDirection direction, CultureInfo culture, FontRunKind kind) {
        Font font = shaping.HarfBuzzFont(typeface);
        HarfBuzzSharp.Buffer buffer = shaping.Buffer;
        bool rtl = direction is TextDirection.RTL;
        Option<(Feature Feature, OpenTypeMetricsTag Size, OpenTypeMetricsTag Offset, float Direction)> variant = style.Variant.Bind(s_variants.Find);
        GlyphInfo[] unfeatured = variant.IsSome ? Shape([.. style.Features]) : [];
        GlyphInfo[] infos = Shape([.. style.Features + variant.Map(static value => value.Feature).ToSeq()]);
        GlyphPosition[] at = buffer.GlyphPositions;
        bool same = variant.IsSome && unfeatured.Select(static info => info.Codepoint).SequenceEqual(infos.Select(static info => info.Codepoint));
        float scale = PerUnit(typeface, style.FontSize);
        (float em, float raised) = (from value in variant
                                    where same
                                    from size in Position(font, value.Size)
                                    from rise in Position(font, value.Offset)
                                    select (Em: PerUnit(typeface, size), Rise: value.Direction * rise * scale)).IfNone((Em: 1f, Rise: 0f));
        int[] clusters = System.Array.ConvertAll(infos, info => (int)info.Cluster - offset + text.Start);
        float[] natural = [.. at.Select((place, index) => place.XAdvance is 0 && text[clusters[index] - text.Start] is 0x2029 ? style.FontSize * 2f / 3f : place.XAdvance * scale * em)];
        int[] edges = [.. Enumerable.Range(0, clusters.Length).Where(index => index is 0 || clusters[index] != clusters[index - 1]), clusters.Length];
        float[] advances = [.. Enumerable.Range(0, edges.Length - 1).Select(group => TensorPrimitives.Sum<float>(natural.AsSpan(edges[group]..edges[group + 1])) + style.LetterSpacing)];
        float[] snapped = style.Cell.Map(cell => System.Array.ConvertAll(advances, advance => advance > 0f ? float.Max(1f, MathF.Round(advance / cell, MidpointRounding.ToEven)) * cell : advance)).IfNone(advances);
        float[] pens = [.. toSeq(snapped).Scan(0f, static (pen, advance) => pen + advance)];
        return new Typeset.Run(text, style, typeface, direction,
            System.Array.ConvertAll(infos, static info => (ushort)info.Codepoint),
            (SKPoint[])[.. Enumerable.Range(0, advances.Length).SelectMany(group => Enumerable.Range(edges[group], edges[group + 1] - edges[group]).Select(index => new SKPoint(
                pens[group] + ((snapped[group] - advances[group]) / 2f) + TensorPrimitives.Sum<float>(natural.AsSpan(edges[group]..index)) + (at[index].XOffset * scale * em),
                -raised - (at[index].YOffset * scale * em))))],
            clusters,
            advances.Length is 0 ? new float[text.Length + 1] : (float[])[.. (rtl ? Enumerable.Range(0, advances.Length).Reverse() : Enumerable.Range(0, advances.Length)).SelectMany(Carets), rtl ? 0f : pens[^1]],
            (int[])[.. infos.Zip(clusters).Where(static held => held.First.GlyphFlags.HasFlag(GlyphFlags.UnsafeToBreak)).Select(static held => held.Second)],
            shaping.Metrics(typeface, style.FontSize * em), em, raised, kind);

        IEnumerable<float> Carets(int group) {
            int next = rtl ? group - 1 : group + 1;
            int stop = next >= 0 && next < advances.Length ? clusters[edges[next]] : text.Start + text.Length;
            return Enumerable.Repeat(rtl ? pens[group + 1] : pens[group], stop - clusters[edges[group]]);
        }

        GlyphInfo[] Shape(Feature[] features) {
            buffer.Reset();
            buffer.Flags = (offset is 0 ? BufferFlags.BeginningOfText : BufferFlags.Default) | (offset + text.Length == context.Length ? BufferFlags.EndOfText : BufferFlags.Default);
            buffer.Direction = rtl ? Direction.RightToLeft : Direction.LeftToRight;
            buffer.Language = shaping.LanguageOf(style.Language.IfNone(culture));
            buffer.AddUtf32(context.AsSpan(), offset, text.Length);
            buffer.GuessSegmentProperties();
            font.Shape(buffer, features);
            return buffer.GlyphInfos;
        }
    }

    private static Typeset.Run Masked(Shaping shaping, Slice<int> text, TextStyle style, SKTypeface typeface, TextDirection direction, FontRunKind kind) {
        Font font = shaping.HarfBuzzFont(typeface);
        uint glyph = font.TryGetGlyph(style.ReplacementCharacter, out uint mask) ? mask : 0u;
        float advance = (font.GetHorizontalGlyphAdvance(glyph) * PerUnit(typeface, style.FontSize)) + style.LetterSpacing;
        bool rtl = direction is TextDirection.RTL;
        string value = Utf32Utils.FromUtf32(text);
        Utf32Buffer decoded = [with(value)];
        Seq<(int Start, int End)> graphemes = Graphemes(value).Map(held => (decoded.Utf16OffsetToUtf32Offset(held.Start), decoded.Utf16OffsetToUtf32Offset(held.End))).Strict();
        int count = graphemes.Count;
        return new Typeset.Run(text, style, typeface, direction,
            Enumerable.Repeat((ushort)glyph, count).ToArray(),
            Enumerable.Range(0, count).Select(index => new SKPoint(index * advance, 0f)).ToArray(),
            Enumerable.Range(0, count).Select(index => text.Start + graphemes[rtl ? count - index - 1 : index].Start).ToArray(),
            (float[])[.. graphemes.Map((held, index) => toSeq(Enumerable.Repeat((rtl ? count - index : index) * advance, held.End - held.Start))).Flatten(), rtl ? 0f : count * advance],
            ReadOnlyMemory<int>.Empty, shaping.Metrics(typeface, style.FontSize), Kind: kind);
    }

    internal static Option<int> Position(Font font, OpenTypeMetricsTag tag) => font.OpenTypeMetrics.TryGetPosition(tag, out int units) ? Some(units) : None;

    internal static float PerUnit(SKTypeface typeface, float size) => size / typeface.UnitsPerEm;

    // --- [OUTLINES]

    internal static SKRect Bounds(Paragraph paragraph, Seq<Typeset.Line> lines)
        => toSeq(GlyphRuns(paragraph, lines)).Map(static held => {
            (Vector2 least, Vector2 most) = MemoryMarshal.ToEnumerable(held.Run.Positions).Aggregate((Least: new Vector2(float.PositiveInfinity), Most: new Vector2(float.NegativeInfinity)), static (reach, at) => (Vector2.Min(reach.Least, at), Vector2.Max(reach.Most, at)));
            SKFontMetrics metrics = held.Run.Metrics;
            return new SKRect(held.Origin.X + least.X + metrics.XMin, held.Origin.Y + least.Y + metrics.Top, held.Origin.X + most.X + metrics.XMax, held.Origin.Y + most.Y + metrics.Bottom);
        }).Fold(Option<SKRect>.None, static (held, bounds) => Some(held.Map(reach => SKRect.Union(reach, bounds)).IfNone(bounds))).IfNone(SKRect.Empty);

    internal static SKPath Outline(Typeset set) {
        using SKPathBuilder builder = new();
        GlyphRuns(set.Paragraph, set.Lines).ForEach(held => {
            (Typeset.Run run, SKPoint origin) = held;
            using SKFont font = new(run.Typeface, run.FontSize);
            using SKPath glyphs = font.GetTextPath(MemoryMarshal.AsBytes(run.Glyphs.Span), SKTextEncoding.GlyphId, run.Positions.Span);
            builder.AddPath(glyphs, origin.X, origin.Y);
        });
        return builder.Detach();
    }

    internal static Option<SKTextBlob> Along(Typeset set, SKPath path, float offset) {
        using SKTextBlobBuilder builder = new();
        using SKPathMeasure measure = new(path);
        float baseline = set.At(Baseline.First).IfNone(0f);
        float length = measure.Length;
        GlyphRuns(set.Paragraph, set.Lines).ForEach(held => {
            (Typeset.Run run, SKPoint origin) = held;
            using SKPath? along = measure.GetSegment(offset + origin.X + run.Origin, length, startWithMoveTo: true);
            Optional(along).Iter(segment => {
                float[] widths = [.. MemoryMarshal.ToEnumerable(run.Positions).Select(static point => point.X).Append(run.Origin + run.Width).Window(2, static pair => pair[1] - pair[0])];
                SKPoint[] offsets = [.. MemoryMarshal.ToEnumerable(run.Positions).Select(point => new SKPoint(point.X - run.Origin, point.Y + origin.Y - baseline))];
                using SKFont font = new(run.Typeface, run.FontSize);
                builder.AddPathPositionedRun(run.Glyphs.Span, font, widths, offsets, segment);
            });
        });
        return Optional(builder.Build());
    }

    private static IEnumerable<(Typeset.Run Run, SKPoint Origin)> GlyphRuns(Paragraph paragraph, Seq<Typeset.Line> lines)
        => from line in lines.AsEnumerable()
           from held in line.Runs.AsEnumerable()
           where held.Run.Kind is not FontRunKind.TrailingWhitespace && held.Run.Glyphs.Length > 0
           select (held.Run, new SKPoint(held.X - held.Run.Origin + (held.Run.Style.LetterSpacing * paragraph.Lean), line.Y + line.Metrics.Baseline));

    // --- [DRAWING]

    internal static void Paint(SKCanvas canvas, Typeset set, SKPoint origin, TextPaintOptions raster, SKColorF tint, Func<Typeset.Run, Option<SKTextBlob>> blobs) {
        using SKAutoCanvasRestore restore = new(canvas, doSave: true);
        canvas.Translate(origin);
        Seq<(Typeset.Run Run, SKRect Frame)> laid = (from line in set.Lines from held in line.Runs select (held.Run, SKRect.Create(held.X, line.Y, held.Run.Width, line.Metrics.Height))).Strict();
        Seq<(Typeset.Run Run, TextRange Range, SKRect Frame, SKColorF Color, float From, float To)> selected = (
            from selection in set.Paragraph.Selection.ToSeq()
            from held in laid
            where held.Run.Kind is not FontRunKind.Ellipsis && selection.Range.Maximum > held.Run.Text.Start && selection.Range.Minimum < held.Run.End
            select (held.Run, selection.Range, held.Frame, selection.Color,
                held.Frame.Left + held.Run.Caret(int.Max(held.Run.Text.Start, selection.Range.Minimum)), held.Frame.Left + held.Run.Caret(int.Min(held.Run.End, selection.Range.Maximum)))).Strict();
        (laid.Filter(static held => held.Run.Kind is FontRunKind.Normal && held.Run.Style.BackgroundColor != SKColors.Transparent).Map(static held => (held.Frame, Color: held.Run.Style.BackgroundColor))
            + selected.Map(static held => (Frame: new SKRect(float.Min(held.From, held.To), held.Frame.Top, float.Max(held.From, held.To), held.Frame.Bottom), held.Color))).Iter(held => {
                using SKPaint ground = new() { ColorF = held.Color };
                canvas.DrawRect(held.Frame, ground);
            });
        Handles(canvas, selected, raster);
        GlyphRuns(set.Paragraph, set.Lines).ForEach(held => blobs(held.Run).Iter(blob => Inked(canvas, held.Run, blob, held.Origin, held.Run.Style.TextColor == set.Style.TextColor ? tint : held.Run.Style.TextColor, set.Paragraph.Lean, raster.Edging is not SKFontEdging.Alias)));
    }

    private static void Handles(SKCanvas canvas, Seq<(Typeset.Run Run, TextRange Range, SKRect Frame, SKColorF Color, float From, float To)> selected, TextPaintOptions raster)
        => (from held in selected.Filter(_ => raster.SelectionHandleScale > 0f)
            from edge in Seq(
                (Shown: held.Range.Minimum >= held.Run.Text.Start, At: new SKPoint(held.From, held.Frame.Top)),
                (Shown: held.Range.Maximum <= held.Run.End, At: new SKPoint(held.To, held.Frame.Bottom)))
            where edge.Shown
            select (held.Frame, edge.At)).Iter(held => {
                using SKPaint handle = new() { Color = raster.SelectionHandleColor };
                canvas.DrawRect(new SKRect(held.At.X - raster.SelectionHandleScale, held.Frame.Top, held.At.X + raster.SelectionHandleScale, held.Frame.Bottom), handle);
                canvas.DrawCircle(held.At, 5f * raster.SelectionHandleScale, handle);
            });

    private static void Inked(SKCanvas canvas, Typeset.Run run, SKTextBlob blob, SKPoint at, SKColorF color, float lean, bool smooth) {
        bool haloed = run.Style.HaloColor != SKColors.Transparent;
        using SKMaskFilter? blur = haloed && run.Style.HaloBlur > 0f ? SKMaskFilter.CreateBlur(SKBlurStyle.Normal, run.Style.HaloBlur) : null;
        using SKPaint fill = new() { IsAntialias = smooth, ColorF = color };
        using SKPaint halo = new() { Style = SKPaintStyle.Stroke, StrokeCap = SKStrokeCap.Square, StrokeJoin = SKStrokeJoin.Round, IsAntialias = smooth, ColorF = run.Style.HaloColor, StrokeWidth = run.Style.HaloWidth, MaskFilter = blur };
        Seq<SKPaint> inks = haloed ? [halo, fill] : [fill];
        inks.Iter(ink => canvas.DrawText(blob, at.X, at.Y, ink));
        float inset = run.Style.LetterSpacing * lean;
        Rules(run, blob, inset).Iter(rule => {
            using SKPathEffect? dash = rule.Dashed ? SKPathEffect.CreateDash([rule.Weight, rule.Weight], rule.Weight) : null;
            (fill.PathEffect, halo.PathEffect, fill.StrokeWidth, halo.StrokeWidth) = (dash, dash, rule.Weight, rule.Weight + run.Style.HaloWidth);
            toSeq(rule.Edges.Chunk(2)).Filter(static segment => segment is [var from, var to] && from < to).Iter(segment =>
                inks.Iter(ink => canvas.DrawLine(at.X - inset + segment[0], at.Y + rule.Position, at.X - inset + segment[1], at.Y + rule.Position, ink)));
        });
    }

    private static Seq<(float Position, float Weight, bool Dashed, float[] Edges)> Rules(Typeset.Run run, SKTextBlob blob, float inset) {
        float end = run.Origin + run.Width;
        float struck = float.Max(1f, run.Metrics.StrikeoutThickness ?? 1f);
        float thickness = float.Max(1f, run.Metrics.UnderlineThickness ?? 1f);
        float position = float.Max(1f, run.Metrics.UnderlinePosition ?? 0f) - run.Rise;
        float[] gaps = run.Style.Underline is UnderlineStyle.Gapped ? blob.GetIntercepts(position - (thickness / 2f), position + thickness) : [];
        return Some(run).Filter(static held => held.Kind is FontRunKind.Normal).ToSeq().Bind(held =>
            Some((Position: (held.Metrics.StrikeoutPosition ?? 0f) - held.Rise, Weight: struck, Dashed: false, Edges: (float[])[held.Origin, end])).Filter(_ => held.Style.StrikeThrough is not StrikeThroughStyle.None).ToSeq()
            + Some((Position: position, Weight: held.Style.Underline is UnderlineStyle.ImeTargetConverted ? thickness * 2f : thickness, Dashed: held.Style.Underline is UnderlineStyle.ImeInput or UnderlineStyle.ImeConverted,
                Edges: (float[])[held.Origin, .. gaps.Select((gap, index) => gap + inset + (int.IsEvenInteger(index) ? -thickness : thickness)), .. int.IsEvenInteger(gaps.Length) ? [end] : System.Array.Empty<float>()]))
                .Filter(_ => held.Style.Underline is not UnderlineStyle.None).ToSeq());
    }
}
