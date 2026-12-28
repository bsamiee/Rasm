using System.Collections.Generic;
using System.Globalization;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CaretAffinity {
    Leading,
    Trailing,
}

public sealed record TextCaret(SKRect Primary, Option<SKRect> Secondary, int Line, bool IsRtl, float Baseline);

public sealed record TextHit(int Offset, bool Trailing, CaretAffinity Affinity, int Line) {
    public Option<int> Character { get; init; }

    public bool IsInside => Character.IsSome;
}

internal sealed class TextSource(string text, TextDirection baseDirection, CultureInfo culture, Seq<(int Start, int Length, TextStyle Style)> styles) {
    private readonly Lazy<Seq<int>> _words = new(() => TextBoundaries.Words(text, culture));
    private readonly Lazy<Seq<int>> _graphemes = new(() => TextBoundaries.Graphemes(text));

    internal string Text => text;
    internal TextDirection BaseDirection => baseDirection;
    internal Seq<int> WordBoundaries => _words.Value;
    internal Seq<int> GraphemeBoundaries => _graphemes.Value;

    internal static Option<TextLayout> Matching(string text, Option<TextLayout> layout)
        => layout.Filter(set => string.Equals(set.Text, text, StringComparison.Ordinal));

    internal static Seq<int> Graphemes(string text, Option<TextLayout> layout)
        => Matching(text, layout).Map(static set => set.Source.GraphemeBoundaries).IfNone(() => TextBoundaries.Graphemes(text));

    internal Option<TextStyle> StyleAt(int offset)
        => styles.Find(run => offset >= run.Start && offset < run.Start + run.Length).Map(static run => run.Style);
}

public sealed class TextLayout {
    private readonly Lazy<Seq<(GlyphRun Run, SKPoint Origin)>> _glyphs;
    private readonly Lazy<Seq<(int Run, (int Start, int End) Range, SKRect Box)>> _boxes;
    private readonly Lazy<Map<int, Seq<((int Start, int End) Range, SKRect Box)>>> _groups;
    private readonly Lazy<SKRect> _ink;
    private readonly Lazy<float> _pathOutset;
    private readonly Lazy<int[]> _lineEnds;
    private readonly Lazy<float[]> _lineBottoms;

    internal TextLayout(Paragraph paragraph, float width, Seq<TextLine> lines, bool truncated) {
        (Paragraph, Width, Lines, Truncated) = (paragraph, width, lines, truncated);
        Size = new SKSize(lines.Map(static line => line.Width).Max(0f), lines.Last.Map(static line => line.Bottom).IfNone(0f));
        _glyphs = new(() => lines.Bind(line => line.Runs
            .Filter(static held => held.Run.Kind is not RunKind.TrailingWhitespace && held.Run.Glyphs.Length > 0)
            .Map(held => (held.Run, new SKPoint(held.X - held.Run.Origin, line.Baseline)))).Strict());
        _boxes = new(() => (from line in lines
                            from held in line.Runs
                            where held.Run.Kind is RunKind.Normal
                            from run in held.Run.Source.ToSeq()
                            select (Run: run, Range: (paragraph.ToSource(held.Run.Start), paragraph.ToSource(held.Run.End)), Box: line.Box(held))).Strict());
        _groups = new(() => toMap(
            (from box in _boxes.Value.AsEnumerable()
             from label in paragraph.Passage.Runs[box.Run].Group.ToSeq().AsEnumerable()
             select (Group: label, Laid: (box.Range, box.Box)))
            .GroupBy(static held => held.Group, static held => held.Laid)
            .Select(static held => (held.Key, toSeq(held).Strict()))));
        _ink = new(() => GlyphGeometry.Bounds(Glyphs));
        _pathOutset = new(() => GlyphGeometry.PathOutset(this));
        _lineEnds = new(() => [.. lines.Map(static line => line.End)]);
        _lineBottoms = new(() => [.. lines.Map(static line => line.Bottom)]);
    }

    public Paragraph Paragraph { get; }
    public float Width { get; }
    public Seq<TextLine> Lines { get; }
    public bool Truncated { get; }
    public SKSize Size { get; }
    public string Text => Source.Text;
    public Seq<(GlyphRun Run, SKPoint Origin)> Glyphs => _glyphs.Value;
    public Seq<(int Run, (int Start, int End) Range, SKRect Box)> Boxes => _boxes.Value;
    public Map<int, Seq<((int Start, int End) Range, SKRect Box)>> Groups => _groups.Value;
    public SKRect InkBounds => _ink.Value;
    public float PathOutset => _pathOutset.Value;

    public SKRect Overhang
        => new(float.Max(0f, -InkBounds.Left), float.Max(0f, -InkBounds.Top),
            float.Max(0f, InkBounds.Right - Size.Width), float.Max(0f, InkBounds.Bottom - Size.Height));

    internal TextSource Source => Paragraph.Source;

    // --- [DRAWING]

    public Unit Draw(SKCanvas canvas, SKPoint at, SKPaint paint) => Draw(canvas, at, _ => paint);

    public Unit Draw(SKCanvas canvas, SKPoint at, Func<int, SKPaint> paint)
        => Glyphs.Iter(held => held.Run.Blob().Iter(blob => {
            using (blob) {
                int run = held.Run.Source.IfNone(0);
                SKPoint origin = at + held.Origin;
                SKPaint ink = paint(run);
                canvas.DrawText(blob, origin.X, origin.Y, ink);
                Paragraph.Passage.Runs.At(run).Filter(_ => held.Run.Kind is RunKind.Normal).Iter(written =>
                    held.Run.Rules(written.Face.Underline.IfNone(UnderlineStyle.None), written.Face.StrikeThrough.IfNone(StrikeThroughStyle.None))
                        .Bind(static rule => rule.Strokes).Iter(stroke => {
                            stroke.Offset(origin);
                            canvas.DrawRect(stroke, ink);
                        }));
            }
        }));

    public SKPath Outline() => GlyphGeometry.Outline(this);

    public Option<SKTextBlob> Along(SKPath path, float offset) => GlyphGeometry.Along(this, path, offset);

    // --- [CARETS]

    public TextCaret Caret(int offset, CaretAffinity affinity = CaretAffinity.Leading) => CaretAtDisplay(Paragraph.ToDisplay(offset), affinity);

    private TextCaret CaretAtDisplay(int displayOffset, CaretAffinity affinity) {
        int offset = int.Clamp(displayOffset, 0, Paragraph.DisplayText.Length);
        float box = float.IsFinite(Width) ? Width : Size.Width;
        if (Lines.IsEmpty)
            return new TextCaret(SKRect.Create(Paragraph.Lean * box, 0f, 0f, Paragraph.EmptyLineMetrics.Height), None, 0,
                Source.BaseDirection is TextDirection.RightToLeft, Paragraph.EmptyLineMetrics.Baseline);
        int lineIndex = System.Array.BinarySearch(_lineEnds.Value, offset) switch {
            < 0 and var after => int.Min(~after, Lines.Count - 1),
            var exact when affinity is CaretAffinity.Trailing && !Lines[exact].HardBreak => exact,
            var exact => int.Min(exact + 1, Lines.Count - 1),
        };
        TextLine line = Lines[lineIndex];
        Seq<(GlyphRun Run, float X)> runs = line.Runs.Filter(static held => held.Run.Kind is not RunKind.Ellipsis);
        Option<(float X, bool Rtl)> leading = runs.Find(held => offset >= held.Run.Start && offset < held.Run.End).Map(AnchorOf);
        Option<(float X, bool Rtl)> trailing = runs.Find(held => offset == held.Run.End).Map(AnchorOf);
        (Option<(float X, bool Rtl)> primary, Option<(float X, bool Rtl)> alternate) = affinity switch {
            CaretAffinity.Leading => (leading, trailing),
            CaretAffinity.Trailing => (trailing, leading),
        };
        (float x, bool rtl) = (primary | alternate).IfNone(() => (Paragraph.LeanAt(line.Start) * (box - line.Width), Paragraph.DirectionAt(line.Start) is TextDirection.RightToLeft));
        return new TextCaret(Frame(x), alternate.Filter(edge => edge.Rtl != rtl && edge.X != x).Map(edge => Frame(edge.X)), lineIndex, rtl, line.Baseline);

        SKRect Frame(float at) => SKRect.Create(at, line.Top, 0f, line.Height);
        (float X, bool Rtl) AnchorOf((GlyphRun Run, float X) held)
            => (held.X + held.Run.Caret(offset), held.Run.Direction is TextDirection.RightToLeft);
    }

    internal (int Offset, CaretAffinity Affinity) Stepped(int sourceOffset, CaretAffinity affinity, bool moveRight) {
        if (Lines.IsEmpty)
            return (0, CaretAffinity.Leading);
        int displayOffset = Paragraph.ToDisplay(sourceOffset);
        TextCaret current = CaretAtDisplay(displayOffset, affinity);
        List<(int Offset, CaretAffinity Affinity, float X)> stops = VisualStops(current.Line);
        int at = stops.FindIndex(stop => stop.Offset == displayOffset && stop.Affinity == affinity) switch {
            < 0 => Enumerable.Range(0, stops.Count).MinBy(index => float.Abs(stops[index].X - current.Primary.Left)),
            var exact => exact,
        };
        int delta = moveRight ? 1 : -1;
        return FindNext(stops, at + delta, current.Primary.Left).IfNone(() => {
            int lineStep = Paragraph.DirectionAt(Lines[current.Line].Start) is TextDirection.RightToLeft ? -delta : delta;
            int nextLine = current.Line + lineStep;
            if (nextLine < 0 || nextLine >= Lines.Count)
                return (sourceOffset, affinity);
            List<(int Offset, CaretAffinity Affinity, float X)> neighbor = VisualStops(nextLine);
            int entry = moveRight ? 0 : neighbor.Count - 1;
            return FindNext(neighbor, entry, sameLineX: null).IfNone((sourceOffset, affinity));
        });

        Option<(int Offset, CaretAffinity Affinity)> FindNext(List<(int Offset, CaretAffinity Affinity, float X)> list, int start, float? sameLineX) {
            for (int index = start; index >= 0 && index < list.Count; index += delta)
                if (list[index] is var stop && Paragraph.ToSource(stop.Offset) is var mapped
                    && (mapped != sourceOffset || (stop.Affinity != affinity && stop.X != sameLineX)))
                    return (mapped, stop.Affinity);
            return None;
        }
    }

    private List<(int Offset, CaretAffinity Affinity, float X)> VisualStops(int lineIndex) {
        TextLine line = Lines[lineIndex];
        ReadOnlySpan<int> boundaries = Paragraph.DisplayBoundaries;
        bool lineRtl = Paragraph.DirectionAt(line.Start) is TextDirection.RightToLeft;
        List<(int Offset, CaretAffinity Affinity, float X)> stops = [];
        bool prevRtl = lineRtl;
        foreach ((GlyphRun run, float x) in line.Runs.AsEnumerable().Where(static held => held.Run.Kind is not RunKind.Ellipsis).OrderBy(static held => held.X)) {
            int limit = int.Min(run.End, line.ContentEnd);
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

    // --- [POINTS]

    public TextHit Hit(SKPoint at) {
        if (Lines.IsEmpty)
            return new TextHit(0, Trailing: false, CaretAffinity.Leading, 0);
        int index = int.Min(_lineBottoms.Value.UpperBound(at.Y), Lines.Count - 1);
        TextLine line = Lines[index];
        TextHit hit = line.Hit(at.X, Paragraph);
        return hit with {
            Offset = TextBoundaries.Nearest(Source.GraphemeBoundaries, Paragraph.ToSource(hit.Offset), after: hit.Trailing),
            Line = index,
            Character = hit.Character.Filter(_ => at.Y >= line.Top && at.Y < line.Bottom)
                .Map(over => TextBoundaries.Nearest(Source.GraphemeBoundaries, Paragraph.ToSource(over))),
        };
    }

    public Option<int> GroupAt(SKPoint at)
        => Groups.IsEmpty ? None : Hit(at).Character.Bind(Source.StyleAt).Bind(static style => style.Group);

    // --- [RANGES]

    public Seq<SKRect> Selection(int start, int end) {
        (int low, int high) = (Paragraph.ToDisplay(int.Min(start, end)), Paragraph.ToDisplay(int.Max(start, end)));
        return low >= high || Lines.IsEmpty ? [] : Lines.Skip(_lineEnds.Value.UpperBound(low)).TakeWhile(line => line.Start < high).Bind(Selected).Strict();

        Seq<SKRect> Selected(TextLine line) {
            IEnumerable<(float Left, float Right)> segments =
                from held in line.Runs.AsEnumerable()
                where held.Run.Kind is not RunKind.Ellipsis && low < held.Run.End && held.Run.Start < high
                let first = held.X + held.Run.Caret(int.Max(held.Run.Start, low))
                let last = held.X + held.Run.Caret(int.Min(held.Run.End, high))
                where first != last
                orderby float.Min(first, last)
                select (float.Min(first, last), float.Max(first, last));
            return toSeq(segments).Fold(Seq<SKRect>(), (rects, segment) =>
                rects.Last.Filter(last => segment.Left <= last.Right).Match(
                    Some: last => rects.Take(rects.Count - 1).Add(new SKRect(last.Left, last.Top, float.Max(last.Right, segment.Right), last.Bottom)),
                    None: () => rects.Add(new SKRect(segment.Left, line.Top, segment.Right, line.Bottom))));
        }
    }

    public SKRect FirstLine(int start, int end) {
        Seq<SKRect> selected = Selection(start, end);
        return selected.Head.Map(first => selected.TakeWhile(rect => rect.Top.CompareTo(first.Top) is 0).Fold(first, SKRect.Union))
            .IfNone(() => Caret(int.Min(start, end)).Primary);
    }

    public (int Start, int End) LineRange(int offset, CaretAffinity affinity = CaretAffinity.Leading)
        => Lines.IsEmpty ? TextBoundaries.LineAt(Text, offset) : Lines[Caret(offset, affinity).Line].Range;

    public (int Start, int End) WordRange(int offset) => TextBoundaries.Around(Source.WordBoundaries, TextSelection.Clamp(Text, offset));

    public (int Start, int End) CharacterRange(int offset) => TextBoundaries.Around(Source.GraphemeBoundaries, offset);

    internal TextDirection DirectionAt(int offset) => Paragraph.DirectionAt(Paragraph.ToDisplay(offset));
}
