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

namespace Rasm.UI.Typography;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Passage(Shaping Shaping, CultureInfo Culture, TextStyle Style, Seq<(string Text, TextStyle Style)> Faces, TextAlignment Alignment, Option<int> MaxLines,
    Option<float> MaxHeight, Fraction Truncation);

internal sealed record CaretGeometry(SKRect Primary, Option<SKRect> Secondary, int Line, bool IsRtl, float Baseline);

internal readonly record struct TextHit(int Offset, bool Trailing, CaretAffinity Affinity, int Line, int OverLine, int OverOffset, bool IsInside) {
    internal static TextHit Empty { get; } = new(0, false, CaretAffinity.Leading, 0, -1, -1, false);

    internal int ClosestCodePointIndex => Offset;
    internal int OverCodePointIndex => OverOffset;
    internal int ClosestLine => Line;
    internal bool AltCaretPosition => Affinity is CaretAffinity.Trailing;
}

internal sealed class TextSource {
    private readonly Lazy<Seq<int>> _words;
    private readonly Lazy<Seq<int>> _graphemes;
    private readonly Seq<(int Start, int Length, TextStyle Style)> _styles;

    internal TextSource(string text, TextDirection baseDirection, Shaping shaping, CultureInfo culture, Seq<(int Start, int Length, TextStyle Style)> styles) {
        (Text, BaseDirection, _styles) = (text, baseDirection, styles);
        _words = new(() => text.Length is 0 ? [] : shaping.WordBreaks(text, culture));
        _graphemes = new(() => text.Length is 0 ? [] : shaping.GraphemeBreaks(text, culture));
    }

    internal string Text { get; }
    internal TextDirection BaseDirection { get; }
    internal int Length => Text.Length;
    internal Seq<int> WordBoundaryIndicies => _words.Value;
    internal Seq<int> GraphemeBoundaries => _graphemes.Value;

    internal int CodePointToCharacterIndex(int index) => int.Clamp(index, 0, Text.Length);

    internal int CharacterToCodePointIndex(int index) => int.Clamp(index, 0, Text.Length);

    internal Option<TextStyle> StyleAt(int utf16Index)
        => _styles.Find(run => utf16Index >= run.Start && utf16Index < run.Start + run.Length)
            .Map(static run => run.Style);

    public override string ToString() => Text;
}

internal sealed class Typeset(Paragraph paragraph, float width, Seq<Typeset.Line> lines, bool truncated) {
    private readonly Lazy<SKRect> _bounds = new(() => Typesetting.Bounds(paragraph, lines));
    private readonly Lazy<Seq<(Run Run, SKPoint Origin)>> _glyphs = new(() => Typesetting.GlyphRuns(paragraph, lines).Strict());
    private readonly Lazy<Seq<(Run Run, float Start, float[] Advances, SKPoint[] Offsets, float Outset)>> _pathRuns
        = new(() => Typesetting.PathRuns(paragraph, lines));

    internal Paragraph Paragraph => paragraph;
    internal TextSource Source => paragraph.Source;
    internal float Width => width;
    internal Seq<Line> Lines => lines;
    internal Seq<(Run Run, SKPoint Origin)> Glyphs => _glyphs.Value;
    internal Seq<(Run Run, float Start, float[] Advances, SKPoint[] Offsets, float Outset)> PathRuns => _pathRuns.Value;
    internal float PathOutset => PathRuns.Map(static held => held.Outset).Max(0f);
    internal bool Truncated => truncated;
    internal SKSize Size { get; } = new(lines.Map(static line => line.Width).Max(0f), lines.Last.Map(static line => line.Y + line.Metrics.Height).IfNone(0f));
    internal SKRect InkBounds => _bounds.Value;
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
            - (baseline.Rise == Fraction.MinValue ? 0f : line.Runs.Map(static held => held.Run.Metrics.CapHeight + held.Run.Rise).Max(0f) * (float)baseline.Rise));

    internal Option<int> PartAt(SKPoint local)
        => Parts.IsEmpty
            ? None
            : HitTest(local).OverOffset switch {
                >= 0 and var over => Source.StyleAt(over).Bind(static style => style.Part),
                _ => None,
            };

    internal SKRect Caret(int index) => CaretAt(index, CaretAffinity.Leading).Primary;

    internal CaretGeometry CaretAt(int index, CaretAffinity affinity = CaretAffinity.Leading) {
        int clamped = int.Clamp(index, 0, Source.Length);
        float box = float.IsFinite(width) ? width : Size.Width;
        if (Lines.IsEmpty) {
            (float emptyBase, float emptyHeight) = Paragraph.EmptyLineMetrics;
            float emptyX = Paragraph.Lean * box;
            return new(SKRect.Create(emptyX, 0f, 0f, emptyHeight), None, 0, Source.BaseDirection is TextDirection.RTL, emptyBase);
        }
        int lineIndex = LineIndexFor(clamped, affinity);
        Line line = Lines[lineIndex];
        bool baseRtl = Source.BaseDirection is TextDirection.RTL;
        Option<(Run Run, float X)> leading = line.Runs.Find(held => held.Run.Kind is not RunKind.Ellipsis && clamped >= held.Run.Start && clamped < held.Run.End);
        Option<(Run Run, float X)> trailing = line.Runs.Find(held => held.Run.Kind is not RunKind.Ellipsis && clamped == held.Run.End);
        if (leading.IsSome && trailing.IsSome) {
            (Run leadRun, float leadX) = leading.ValueUnsafe();
            (Run trailRun, float trailX) = trailing.ValueUnsafe();
            float xLead = leadX + leadRun.Caret(clamped);
            float xTrail = trailX + trailRun.Caret(clamped);
            bool split = leadRun.Direction != trailRun.Direction && float.Abs(xLead - xTrail) > 0.5f;
            if (split) {
                bool preferTrail = affinity is CaretAffinity.Trailing;
                SKRect primary = SKRect.Create(preferTrail ? xTrail : xLead, line.Y, 0f, line.Metrics.Height);
                SKRect secondary = SKRect.Create(preferTrail ? xLead : xTrail, line.Y, 0f, line.Metrics.Height);
                bool primaryRtl = preferTrail ? trailRun.Direction is TextDirection.RTL : leadRun.Direction is TextDirection.RTL;
                return new(primary, Some(secondary), lineIndex, primaryRtl, line.Y + line.Metrics.Baseline);
            }
        }
        Option<(Run Run, float X)> chosen = affinity is CaretAffinity.Trailing ? trailing || leading : leading || trailing;
        float x = chosen.Map(held => held.X + held.Run.Caret(clamped))
            .IfNone(() => Paragraph.Lean * (box - line.Width));
        bool isRtl = chosen.Map(static held => held.Run.Direction is TextDirection.RTL).IfNone(baseRtl);
        return new(SKRect.Create(x, line.Y, 0f, line.Metrics.Height), None, lineIndex, isRtl, line.Y + line.Metrics.Baseline);
    }

    private int LineIndexFor(int offset, CaretAffinity affinity) {
        for (int index = 0; index < Lines.Count; index++) {
            Line line = Lines[index];
            if (offset < line.End) return index;
            if (offset == line.End && affinity is CaretAffinity.Trailing && !line.HardBreak && index + 1 < Lines.Count) return index;
            if (offset == line.End && index == Lines.Count - 1) return index;
        }
        return Lines.Count - 1;
    }

    internal Seq<SKRect> SelectionRects(int start, int end) {
        int lo = int.Clamp(int.Min(start, end), 0, Source.Length);
        int hi = int.Clamp(int.Max(start, end), 0, Source.Length);
        if (lo >= hi || Lines.IsEmpty) return [];
        List<SKRect> rects = [];
        float box = float.IsFinite(width) ? width : Size.Width;
        float emptyWidth = float.Max(4f, Paragraph.Passage.Style.FontSize * 0.25f);
        foreach (Line line in Lines) {
            if (line.End < lo || line.Start > hi) continue;
            if (line.Runs.IsEmpty && line.Start >= lo && line.Start < hi) {
                float x = Paragraph.Lean * box;
                rects.Add(SKRect.Create(x, line.Y, emptyWidth, line.Metrics.Height));
                continue;
            }
            List<(float Left, float Right)> segments = [];
            foreach ((Run run, float x) in line.Runs) {
                if (run.Kind is RunKind.Ellipsis || hi <= run.Start || lo >= run.End) continue;
                float a = x + run.Caret(int.Max(run.Start, lo));
                float b = x + run.Caret(int.Min(run.End, hi));
                float left = float.Min(a, b);
                float right = float.Max(a, b);
                if (right > left) segments.Add((left, right));
            }
            segments.Sort(static (first, second) => first.Left.CompareTo(second.Left));
            foreach ((float left, float right) in segments) {
                if (rects.Count > 0 && rects[^1].Top.CompareTo(line.Y) is 0 && left <= rects[^1].Right + 0.5f) {
                    SKRect prev = rects[^1];
                    rects[^1] = new SKRect(prev.Left, prev.Top, float.Max(prev.Right, right), prev.Bottom);
                } else {
                    rects.Add(new SKRect(left, line.Y, right, line.Y + line.Metrics.Height));
                }
            }
        }
        return toSeq(rects).Strict();
    }

    internal Option<SKRect> FirstVisualLineBounds(int start, int end) {
        int lo = int.Clamp(int.Min(start, end), 0, Source.Length);
        int hi = int.Clamp(int.Max(start, end), 0, Source.Length);
        if (lo == hi) return Some(CaretAt(lo, CaretAffinity.Leading).Primary);
        Seq<SKRect> selected = SelectionRects(lo, hi);
        if (selected.IsEmpty) return Some(CaretAt(lo, CaretAffinity.Leading).Primary);
        float firstTop = selected[0].Top;
        SKRect firstLine = selected.TakeWhile(rect => rect.Top.CompareTo(firstTop) is 0).Fold(selected[0], SKRect.Union);
        return Some(firstLine);
    }

    internal TextHit HitTest(SKPoint at)
        => (from row in toSeq(Lines.AsEnumerable().Index().TakeUntil(row => at.Y < row.Item.Y + row.Item.Metrics.Height)).Last
            let line = row.Item
            let over = at.Y >= line.Y && at.Y < line.Y + line.Metrics.Height
            let hit = line.HitTest(at.X, Source.Text)
            select hit with {
                Line = row.Index,
                OverLine = over ? row.Index : -1,
                OverOffset = over ? hit.OverOffset : -1,
                IsInside = over && hit.OverOffset >= 0,
            }).IfNone(TextHit.Empty);

    internal sealed record Run(int Start, int Length, TextStyle Style, SKTypeface Typeface, byte BidiLevel,
        ReadOnlyMemory<ushort> Glyphs, ReadOnlyMemory<SKPoint> Positions, ReadOnlyMemory<int> Clusters, ReadOnlyMemory<float> Carets,
        ReadOnlyMemory<int> Unsafe, SKFontMetrics Metrics, float Em = 1f, float Rise = 0f, RunKind Kind = RunKind.Normal) {
        private static readonly Comparer<int> s_descending = Comparer<int>.Create(static (first, second) => second.CompareTo(first));
        private Comparer<int> Order => Direction is TextDirection.RTL ? s_descending : Comparer<int>.Default;
        internal TextDirection Direction => (BidiLevel & 1) is 1 ? TextDirection.RTL : TextDirection.LTR;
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
        internal TextHit HitTest(float x, string text) {
            if (Runs.IsEmpty) return new(Start, false, CaretAffinity.Leading, 0, -1, -1, false);
            if (HardBreak && End > Start && text[End - 1] is '\n' or '\r' or '\u2028' or '\u2029') {
                int beforeBreak = End - 1;
                if (beforeBreak > Start && text[beforeBreak] is '\n' && text[beforeBreak - 1] is '\r') beforeBreak--;
                Option<(Run Run, float X)> hit = Runs.Find(held => held.Run.Kind is not RunKind.Ellipsis && x >= held.X && x < held.X + held.Run.Width);
                if (hit.IsNone) {
                    Option<(int Index, int Over, bool Trailing)> edge = Beside(x);
                    if (edge.Exists(held => held.Index >= End))
                        return new(beforeBreak, true, CaretAffinity.Trailing, 0, -1, -1, false);
                }
            }
            return (Over(x, text) | Beside(x)).Map(hit => new TextHit(
                hit.Index,
                hit.Trailing,
                hit.Index == End && !HardBreak ? CaretAffinity.Trailing : hit.Trailing ? CaretAffinity.Trailing : CaretAffinity.Leading,
                0,
                hit.Over >= 0 ? 0 : -1,
                hit.Over,
                hit.Over >= 0)).IfNone(new TextHit(Start, false, CaretAffinity.Leading, 0, -1, -1, false));
        }

        private Option<(int Index, int Over, bool Trailing)> Over(float x, string text)
            => from held in Runs.Find(held => held.Run.Kind is not RunKind.Ellipsis && x >= held.X && x < held.X + held.Run.Width)
               let stops = held.Run.Stops
               from cluster in toSeq(stops.AsEnumerable()
                   .Window(2, pair => (Start: pair[0], End: pair[1], X1: held.X + held.Run.Caret(pair[0]), X2: held.X + held.Run.Caret(pair[1]))))
                   .Find(cluster => x >= float.Min(cluster.X1, cluster.X2) && x < float.Max(cluster.X1, cluster.X2))
               let leads = (x < float.Lerp(cluster.X1, cluster.X2, 0.5f)) == (held.Run.Direction is TextDirection.LTR)
               let isBreak = cluster.Start < text.Length && text[cluster.Start] is '\n' or '\r' or '\u2028' or '\u2029'
               select leads || isBreak ? (cluster.Start, cluster.Start, false) : (cluster.End, cluster.Start, true);

        private Option<(int Index, int Over, bool Trailing)> Beside(float x)
            => Runs.AsEnumerable().Where(static held => held.Run.Kind is not RunKind.Ellipsis)
                .Select(held => {
                    bool before = (x < held.X) == (held.Run.Direction is TextDirection.LTR);
                    return (Index: before ? held.Run.Start : held.Run.End, X: x < held.X ? held.X : held.X + held.Run.Width, Trailing: !before);
                })
                .OrderBy(edge => MathF.Abs(edge.X - x))
                .Select(static edge => Some((edge.Index, -1, edge.Trailing)))
                .FirstOrDefault();

        internal static (float Baseline, float Height) Measure(IEnumerable<Run> runs, (float Baseline, float Height) fallback) {
            bool any = false;
            float baseline = 0f;
            float descent = 0f;
            foreach (Run run in runs) {
                any = true;
                baseline = float.MaxNumber(baseline, run.Leading - run.Metrics.Ascent + run.Rise);
                descent = float.MaxNumber(descent, run.Leading + run.Metrics.Descent - run.Rise);
            }
            return any ? (baseline, baseline + descent) : fallback;
        }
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

    internal Paragraph(Passage passage) {
        (Passage, Shaping shaping) = (passage, passage.Shaping);
        Seq<(int Start, int Length, TextStyle Style)> styleRuns = passage.Faces
            .Filter(static face => face.Text.Length > 0)
            .Offsets(0, static (offset, face) => offset + face.Text.Length, static (face, start) => (start, face.Text.Length, face.Style))
            .Strict();
        _text = string.Concat(passage.Faces.Map(static face => face.Text));
        _bidi = Bidi.Resolve(_text, passage.Style.TextDirection, passage.Culture);
        Source = new TextSource(_text, _bidi.BaseDirection, shaping, passage.Culture, styleRuns);
        EmptyLineMetrics = PrimaryMetrics(shaping, passage.Style);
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
    internal Typeset Natural => _natural.Value;
    internal float MinContent => _minContent.Value;
    internal float Lean => Typesetting.Alignment(Passage.Alignment, Source.BaseDirection);
    private bool SingleLine => Passage.MaxLines.Exists(static max => max is 1);

    private static (float Baseline, float Height) PrimaryMetrics(Shaping shaping, TextStyle style) {
        SKTypeface face = shaping.Instance(shaping.Typeface(style), style);
        using SKFont font = new(face, style.FontSize);
        SKFontMetrics metrics = font.Metrics;
        float leading = ((metrics.Descent - metrics.Ascent) * (style.LineHeight - 1f) + metrics.Leading) / 2f;
        float baseline = float.Max(0f, leading - metrics.Ascent);
        float descent = float.Max(0f, leading + metrics.Descent);
        return (baseline, float.Max(style.FontSize, baseline + descent));
    }

    // --- [LINES]

    private sealed record Chunk(int Start, int End, Seq<Typeset.Run> Runs, (float Baseline, float Height) FallbackMetrics, bool HardBreak = false) {
        internal float Width { get; } = Typesetting.Width(Runs);
        internal (float Baseline, float Height) Metrics { get; } = Typeset.Line.Measure(Runs, FallbackMetrics);
    }

    internal Typeset At(float width) {
        float available = float.IsFinite(width) ? width : float.PositiveInfinity;
        int most = Passage.MaxLines.IfNone(int.MaxValue);
        Seq<Chunk> flowed = (_unbroken.Take(most).ForAll(chunk => chunk.Width <= available) ? _unbroken : Wrapped(available)).Take(most);
        Seq<Chunk> withTrailing = flowed.Count < most && flowed.Last.Exists(static last => last.HardBreak)
            ? flowed.Add(new Chunk(Source.Length, Source.Length, [], flowed.Last.Map(static last => last.Metrics).IfNone(EmptyLineMetrics)))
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
        IEnumerable<int> stops = Source.GraphemeBoundaries.Where(stop => stop > first && stop <= ends[nearest])
            .Concat(Runs(first, ends[nearest]).SelectMany(static run => run.Stops).Where(stop => stop > first && stop <= ends[nearest]))
            .Distinct().Order();
        return (toSeq(Enumerable.Range(nearest, farthest - nearest + 1).Reverse()).Map(index => Ranged(first, ends[index], measures[index])).Find(chunk => chunk.Width <= available)
                || toSeq(stops.Where(stop => _reach.Value[stop] <= space).Reverse()).Map(stop => Ranged(first, stop, stop)).Find(chunk => chunk.Width <= available)
                || toSeq(stops).Head.Map(stop => Ranged(first, stop, stop)))
            .IfNone(() => Ranged(first, ends[nearest], ends[nearest]));
    }

    private Typeset.Line Positioned(Chunk plan, float top, float box) {
        bool rtl = Source.BaseDirection is TextDirection.RTL;
        Seq<(int Order, Typeset.Run Run)> ordered = plan.Runs.Map(static (run, order) => (Order: order, Run: run)).Strict();
        Seq<(int Order, Typeset.Run Run)> hanging = ordered.Filter(static held => held.Run.Kind is RunKind.TrailingWhitespace).Strict();
        Seq<(int Order, Typeset.Run Run)> content = ordered.Filter(static held => held.Run.Kind is not RunKind.TrailingWhitespace).Strict();
        Seq<(int Order, Typeset.Run Run)> placed = Bidi.VisualOrder(content, static held => held.Run.BidiLevel);
        float origin = Lean * (box - plan.Width) - (rtl ? hanging.Sum(static held => held.Run.Width) : 0f);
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

    private static bool HasHardBreak(string text) {
        for (int index = 0; index < text.Length; index++) {
            if (IsHardBreakChar(text, index)) return true;
        }
        return false;
    }

    private static bool IsHardBreakChar(string text, int index) {
        int cp = char.IsLowSurrogate(text[index]) && index > 0 && char.IsHighSurrogate(text[index - 1])
            ? char.ConvertToUtf32(text[index - 1], text[index])
            : text[index];
        return UChar.GetIntPropertyValue(cp, UProperty.Line_Break)
            is LineBreak.MandatoryBreak or LineBreak.CarriageReturn or LineBreak.LineFeed or LineBreak.NextLine;
    }

    private static int Past<T>(T[] sorted, T sought) where T : IComparisonOperators<T, T, bool>
        => ~System.Array.BinarySearch(sorted, sought, Comparer<T>.Create(static (held, bound) => held <= bound ? -1 : 1));

    private IEnumerable<Typeset.Run> Runs(int first, int last)
        => _runs.Skip(Past(_ends, first)).TakeWhile(run => run.Start < last);

    private int Measured(int end, int floor) {
        for (int measure = end; measure > floor; measure--) {
            if (_text[measure - 1] is not ' ' && !IsHardBreakChar(_text, measure - 1)) return measure;
        }
        return floor;
    }

    private Chunk Ranged(int first, int last, int measure) {
        byte[] lineLevels = _bidi.LineLevels(first, last);
        string lineText = _text[first..last];
        List<Typeset.Run> built = [];
        foreach (Typeset.Run run in Runs(first, last)) {
            int start = int.Max(first, run.Start);
            int stop = int.Min(last, run.End);
            int cut = int.Clamp(measure, start, stop);
            foreach ((int begin, int end, RunKind kind) in Seq((start, cut, RunKind.Normal), (cut, stop, RunKind.TrailingWhitespace))) {
                if (begin >= end) continue;
                int segStart = begin;
                byte currentLevel = lineLevels[begin - first];
                for (int idx = begin + 1; idx <= end; idx++) {
                    if (idx < end && lineLevels[idx - first] == currentLevel) continue;
                    bool safeSlice = currentLevel == run.BidiLevel && run.Cuts(segStart) && run.Cuts(idx);
                    built.Add(safeSlice
                        ? run.Slice(segStart, idx, kind)
                        : Typesetting.Shaped(Passage.Shaping, lineText, segStart - first, segStart, idx - segStart, run.Style, run.Typeface, currentLevel, Passage.Culture, kind));
                    segStart = idx;
                    if (idx < end) currentLevel = lineLevels[idx - first];
                }
            }
        }
        return new Chunk(first, last, toSeq(built).Strict(), EmptyLineMetrics, EndsWithHardBreak(last));
    }

    // --- [ELISION]

    private Typeset.Run Mark() {
        const string Ellipsis = "…";
        TextStyle plain = Passage.Style with { Variant = None };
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
        Typeset.Run marker = _mark.Value;
        float budget = float.Max(0f, available - marker.Width);
        float headBudget = SingleLine ? budget * (float)Passage.Truncation : budget;
        float total = entries.Sum(static run => run.Width);
        Seq<(int At, float Prefix)> stops = toSeq(entries.Offsets(0f, static (sum, run) => sum + run.Width,
            static (run, reach) => run.Stops.Map(stop => (At: stop, Prefix: reach + run.Advance(run.Start, stop))).AsEnumerable())
            .SelectMany(identity).DistinctBy(static stop => stop.At).OrderBy(static stop => stop.At)).Strict();
        return new Chunk(chunk.Start, end, (
            from head in stops.Rev()
            where head.Prefix <= headBudget
            let prefix = entries.Filter(run => run.Start < head.At).Map(run => run.Slice(run.Start, int.Min(head.At, run.End), run.Kind))
            from tail in stops.Filter(stop => stop.At >= head.At)
            where total - tail.Prefix <= budget - head.Prefix
            let joined = Joined(prefix.Add(marker) + entries.Filter(run => run.End > tail.At).Map(run => run.Slice(int.Max(tail.At, run.Start), run.End, run.Kind)))
            where Typesetting.Width(joined) <= available
            select joined).Head.IfNone(() => [marker]), EmptyLineMetrics);
    }

    private Seq<Typeset.Run> Joined(Seq<Typeset.Run> parts) {
        Seq<(Typeset.Run Run, string Slice, int Offset)> pieces = parts
            .Offsets(0, static (offset, run) => offset + run.Length, (run, offset) => (
                Run: run,
                Slice: run.Kind is RunKind.Ellipsis ? "…" : _text.Substring(run.Start, run.Length),
                Offset: offset))
            .Strict();
        string displayed = string.Concat(pieces.Map(static held => held.Slice));
        Bidi.Result displayBidi = Bidi.Resolve(displayed, Source.BaseDirection, Passage.Culture);
        Seq<(int Start, int Length, TextStyle Style)> styleRuns = pieces.Map(static piece => (piece.Offset, piece.Slice.Length, piece.Run.Style)).Strict();
        Seq<(int Start, int Length, TextStyle Style, SKTypeface Typeface, byte Level)> items = Typesetting.Itemize(Passage.Shaping, displayed, styleRuns, displayBidi, Passage.Culture);
        return (from piece in pieces
                from item in items
                let begin = int.Max(piece.Offset, item.Start)
                let end = int.Min(piece.Offset + piece.Slice.Length, item.Start + item.Length)
                where begin < end
                let originalStart = piece.Run.Kind is RunKind.Ellipsis ? 0 : piece.Run.Start + (begin - piece.Offset)
                select Typesetting.Shaped(Passage.Shaping, displayed, begin, originalStart, end - begin, item.Style, item.Typeface, item.Level, Passage.Culture, piece.Run.Kind))
            .Strict();
    }
}
