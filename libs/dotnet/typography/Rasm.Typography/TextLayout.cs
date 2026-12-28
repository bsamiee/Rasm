using System.Collections.Concurrent;
using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Geometry.Curves;
using Rasm.Traversals;
using Rasm.Unicode;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CaretAffinity {
    Leading,
    Trailing,
}

public sealed record TextCaret(int Offset, CaretAffinity Affinity) {
    public SKRect Primary { get; init; }
    public Option<SKRect> Secondary { get; init; }
    public int Line { get; init; }
    public bool IsRtl { get; init; }
    public float Baseline { get; init; }
}

public sealed record TextLine {
    internal TextLine(Seq<(GlyphRun Run, float X)> runs, int start, int end, int contentEnd) => (Runs, Start, End, ContentEnd) = (runs, start, end, contentEnd);

    public (int Start, int End) Range { get; internal init; }
    public SKRect Bounds { get; internal init; }
    public float Width { get; internal init; }
    public float Baseline { get; internal init; }
    public bool HardBreak { get; internal init; }
    public float Top => Bounds.Top;
    public float Height => Bounds.Height;
    public float Bottom => Bounds.Bottom;

    internal Seq<(GlyphRun Run, float X)> Runs { get; }
    internal int Start { get; }
    internal int End { get; }
    internal int ContentEnd { get; }

    internal (int Offset, CaretAffinity Affinity, bool Trailing, Option<int> Over) Hit(float x, Paragraph paragraph)
        => (Over(x, paragraph) || Beside(x)).Map(hit => {
            int offset = int.Min(hit.Index, ContentEnd);
            return (offset, hit.Trailing || (offset == End && !HardBreak) ? CaretAffinity.Trailing : CaretAffinity.Leading, hit.Trailing, hit.Over);
        }).IfNone((Start, CaretAffinity.Leading, false, None));

    private Option<(int Index, Option<int> Over, bool Trailing)> Over(float x, Paragraph paragraph)
        => Runs.Find(held => held.Run.Kind is not RunKind.Ellipsis && x >= held.X && x < held.X + held.Run.Width).Bind(held => {
            ReadOnlySpan<int> stops = paragraph.DisplayBoundaries;
            int[] edges = [held.Run.Start, .. stops[stops.UpperBound(held.Run.Start)..stops.UpperBound(held.Run.End - 1)], held.Run.End];
            return toSeq(Enumerable.Range(1, edges.Length - 1))
                .Map(index => (From: edges[index - 1], To: edges[index], Lead: held.X + held.Run.Caret(edges[index - 1]), Trail: held.X + held.Run.Caret(edges[index])))
                .Find(cell => x >= float.Min(cell.Lead, cell.Trail) && x < float.Max(cell.Lead, cell.Trail))
                .Map(cell => (x < float.Lerp(cell.Lead, cell.Trail, 0.5f)) == (held.Run.Direction is TextDirection.LeftToRight) || cell.From >= ContentEnd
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
}

public sealed class TextLayout {
    private sealed record Letters(Option<int> Run, SKTextBlob Blob, SKPoint Origin, Seq<SKRect> Through, Seq<SKRect> Under);

    private readonly ConcurrentDictionary<Option<(SKPixelGeometry Geometry, bool Independent)>, Lazy<Seq<Letters>>> _letters = new();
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
                            select (Run: run, Range: (paragraph.ToSource(held.Run.Start), paragraph.ToSource(held.Run.End)),
                                Box: SKRect.Create(held.X, line.Top, held.Run.Width, line.Height))).Strict());
        _groups = new(() => toMap(
            (from box in _boxes.Value.AsEnumerable()
             from label in paragraph.Runs[box.Run].Group.ToSeq().AsEnumerable()
             select (Group: label, Laid: (box.Range, box.Box)))
            .GroupBy(static held => held.Group, static held => held.Laid)
            .Select(static held => (held.Key, toSeq(held).Strict()))));
        _ink = new(Inked);
        _pathOutset = new(Outset);
        _lineEnds = new(() => [.. lines.Map(static line => line.End)]);
        _lineBottoms = new(() => [.. lines.Map(static line => line.Bottom)]);
    }

    public FontCatalog Fonts => Paragraph.Fonts;
    public Seq<TextRun> Runs => Paragraph.Runs;
    public TextStyle TextStyle => Paragraph.TextStyle;
    public CultureInfo Culture => Paragraph.Culture;
    public ParagraphStyle Style => Paragraph.Style;
    public string Text => Paragraph.Text;
    public float Width { get; }
    public Seq<TextLine> Lines { get; }
    public bool Truncated { get; }
    public SKSize Size { get; }
    public float CapHeight => Paragraph.CapHeight;
    public float MinContentWidth => Paragraph.MinContentWidth;
    public Seq<(GlyphRun Run, SKPoint Origin)> Glyphs => _glyphs.Value;
    public Seq<(int Run, (int Start, int End) Range, SKRect Box)> Boxes => _boxes.Value;
    public Map<int, Seq<((int Start, int End) Range, SKRect Box)>> Groups => _groups.Value;
    public SKRect InkBounds => _ink.Value;

    [Description("Lines and all ink that reaches past them")]
    public SKRect Bounds => SKRect.Union(SKRect.Create(Size), InkBounds);
    public float PathOutset => _pathOutset.Value;
    internal Paragraph Paragraph { get; }

    [Description("The same text in lines of another width, with nothing shaped again")]
    public TextLayout At(float width) => Paragraph.At(width);

    internal static Option<TextLayout> Matching(string text, Option<TextLayout> layout) => layout.Filter(set => string.Equals(set.Text, text, StringComparison.Ordinal));

    internal static Seq<int> Graphemes(string text, Option<TextLayout> layout)
        => Matching(text, layout).Map(static set => set.Paragraph.GraphemeBoundaries).IfNone(() => TextBoundaries.Graphemes(text));

    // --- [DRAWING]

    public Unit Draw(SKCanvas canvas, SKPoint at, SKPaint paint) => Draw(canvas, at, _ => paint);

    [Description("Draws each written run in the paint given for its place in the text, an ellipsis for none, and leaves out a run without a paint. An underline takes the paint of its letters unless it has one of its own")]
    public Unit Draw(SKCanvas canvas, SKPoint at, Func<Option<int>, SKPaint?> paint, Func<Option<int>, SKPaint?>? underline = null, SKSurfaceProperties? surface = null)
        => Lettered(surface ?? canvas.Surface?.SurfaceProperties).Iter(letters => {
            Optional(paint(letters.Run)).Iter(ink => {
                canvas.DrawText(letters.Blob, at.X + letters.Origin.X, at.Y + letters.Origin.Y, ink);
                Lined(letters.Through, ink);
            });
            Optional((underline ?? paint)(letters.Run)).Iter(ink => Lined(letters.Under, ink));

            void Lined(Seq<SKRect> lines, SKPaint ink) => lines.Iter(line => {
                line.Offset(at);
                canvas.DrawRect(line, ink);
            });
        });

    private Seq<Letters> Lettered(SKSurfaceProperties? surface) {
        return _letters.GetOrAdd(Optional(surface).Map(static held => (held.PixelGeometry, held.IsUseDeviceIndependentFonts)),
            static (_, input) => new Lazy<Seq<Letters>>(() => Placed(input.Layout, input.Surface)), (Layout: this, Surface: surface)).Value;

        static Seq<Letters> Placed(TextLayout layout, SKSurfaceProperties? surface)
            => layout.Glyphs.Choose(held => Optional(held.Run.Blob(surface)).Map(blob => {
                (Seq<SKRect> through, Seq<SKRect> under) = held.Run.Source.Match(
                    Some: run => held.Run.Lines(layout.Runs[run].TextStyle.IfNone(layout.TextStyle), blob),
                    None: static () => (Seq<SKRect>(), Seq<SKRect>()));
                return new Letters(held.Run.Source, blob, held.Origin, Moved(through), Moved(under));

                Seq<SKRect> Moved(Seq<SKRect> lines) => lines.Map(line => {
                    line.Offset(held.Origin);
                    return line;
                }).Strict();
            })).Strict();
    }

    // --- [OUTLINES]

    [Description("One path around the letters and their lines, with no seam where letters join, to stroke, clip or cut. Its origin is the top left of the layout")]
    public SKPath Outline() {
        using SKPathBuilder drawn = new();
        using SKPath.OpBuilder union = new();
        using SKPath merged = new();
        foreach ((GlyphRun run, SKPoint origin) in Glyphs) {
            using SKFont font = run.Font();
            Added(font.GetTextPath(MemoryMarshal.AsBytes(run.Glyphs.Span), SKTextEncoding.GlyphId, [.. run.Positions.ToArray().Select(at => at + origin)]));
        }

        foreach (SKRect line in Lettered(surface: null).Bind(static letters => letters.Through + letters.Under)) {
            using SKPathBuilder stroke = new();
            stroke.AddRect(line);
            Added(stroke.Detach());
        }

        return (union.Resolve(merged) ? Optional(merged.ToWinding()) : None).IfNone(drawn.Detach);

        void Added(SKPath part) {
            using SKPath held = part;
            drawn.AddPath(held);
            union.Add(held, SKPathOp.Union);
        }
    }

    [Description("The outline as the lines and curves a drawing or a machine takes")]
    public VectorPath ToVectorPath() {
        using SKPath outline = Outline();
        return VectorPath.Read(outline.ToSvgPathData()).Path;
    }

    [Description("The letters of the first line turned along a path, from a distance along it")]
    public Option<SKTextBlob> Along(SKPath path, float offset) {
        using SKTextBlobBuilder builder = new();
        using SKPathMeasure measure = new(path);
        float length = measure.Length;
        foreach ((GlyphRun run, SKPoint origin) in PathGlyphs) {
            using MemoryOwner<ushort> glyphs = MemoryOwner<ushort>.Allocate(run.Glyphs.Length);
            using MemoryOwner<SKRotationScaleMatrix> transforms = MemoryOwner<SKRotationScaleMatrix>.Allocate(run.Glyphs.Length);
            int count = 0;
            for (int index = 0; index < run.Glyphs.Length; index++) {
                SKPoint at = run.Positions.Span[index] + origin;
                float half = run.Advances.Span[index] / 2f;
                float center = offset + at.X + half;
                if (center >= 0f && center < length && measure.GetPositionAndTangent(center, out SKPoint point, out SKPoint tangent)) {
                    glyphs.Span[count] = run.Glyphs.Span[index];
                    transforms.Span[count++] = new SKRotationScaleMatrix(tangent.X, tangent.Y,
                        point.X - tangent.X * half - tangent.Y * at.Y, point.Y - tangent.Y * half + tangent.X * at.Y);
                }
            }

            if (count > 0) {
                using SKFont font = run.Font();
                builder.AddRotationScaleRun(glyphs.Span[..count], font, transforms.Span[..count]);
            }
        }

        return Optional(builder.Build());
    }

    private Seq<(GlyphRun Run, SKPoint Origin)> PathGlyphs
        => Glyphs.Map(held => (held.Run, held.Origin - new SKPoint(0f, Lines.Head.Map(static line => line.Baseline).IfNone(0f))));

    private float Outset()
        => PathGlyphs.Bind(static held => toSeq(held.Run.Positions.ToArray().Zip(held.Run.Advances.ToArray(), (at, advance) => {
            (SKFontMetrics metrics, float y, float half) = (held.Run.Metrics, at.Y + held.Origin.Y, advance / 2f);
            return float.Hypot(float.Max(float.Abs(metrics.XMin - half), float.Abs(metrics.XMax - half)), float.Max(float.Abs(metrics.Top + y), float.Abs(metrics.Bottom + y)));
        }))).Max(0f);

    private SKRect Inked() {
        Span<SKRect> scratch = stackalloc SKRect[64];
        SKRect ink = SKRect.Empty;
        foreach ((GlyphRun run, SKPoint origin) in Glyphs) {
            int count = run.Glyphs.Length;
            using MemoryOwner<SKRect>? rented = count > scratch.Length ? MemoryOwner<SKRect>.Allocate(count) : null;
            Span<SKRect> bounds = rented is null ? scratch[..count] : rented.Span;
            using SKFont font = run.Font();
            font.GetGlyphWidths(run.Glyphs.Span, [], bounds);
            for (int index = 0; index < count; index++)
                if (bounds[index] is { IsEmpty: false } rect) {
                    rect.Offset(run.Positions.Span[index] + origin);
                    ink = ink.IsEmpty ? rect : SKRect.Union(ink, rect);
                }
        }

        return ink;
    }

    // --- [CARETS]

    public TextCaret Caret(int offset, CaretAffinity affinity = CaretAffinity.Leading) => CaretAtDisplay(Paragraph.ToDisplay(offset), affinity);

    public TextCaret Caret(SKPoint at) {
        (int offset, CaretAffinity affinity, _) = Hit(at);
        return Caret(offset, affinity);
    }

    private TextCaret CaretAtDisplay(int displayOffset, CaretAffinity affinity) {
        int offset = int.Clamp(displayOffset, 0, Paragraph.DisplayText.Length);
        TextCaret caret = new(Paragraph.ToSource(offset), affinity);
        float box = float.IsFinite(Width) ? Width : Size.Width;
        if (Lines.IsEmpty)
            return caret with {
                Primary = SKRect.Create(Paragraph.Lean * box, 0f, 0f, Paragraph.EmptyLineMetrics.Height),
                IsRtl = Paragraph.DirectionAt(0) is TextDirection.RightToLeft,
                Baseline = Paragraph.EmptyLineMetrics.Baseline,
            };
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
        return caret with {
            Primary = Frame(x),
            Secondary = alternate.Filter(edge => edge.Rtl != rtl && edge.X != x).Map(edge => Frame(edge.X)),
            Line = lineIndex,
            IsRtl = rtl,
            Baseline = line.Baseline,
        };

        SKRect Frame(float at) => SKRect.Create(at, line.Top, 0f, line.Height);
        (float X, bool Rtl) AnchorOf((GlyphRun Run, float X) held)
            => (held.X + held.Run.Caret(offset), held.Run.Direction is TextDirection.RightToLeft);
    }

    // --- [MOVES]

    internal (int Offset, CaretAffinity Affinity) Stepped(int sourceOffset, CaretAffinity affinity, bool right, bool byWord) {
        if (Lines.IsEmpty)
            return (0, CaretAffinity.Leading);
        int displayOffset = Paragraph.ToDisplay(sourceOffset);
        TextCaret current = CaretAtDisplay(displayOffset, affinity);
        List<(int Offset, CaretAffinity Affinity, float X, bool Inked)> stops = VisualStops(current.Line);
        int at = stops.FindIndex(stop => stop.Offset == displayOffset && stop.Affinity == affinity) switch {
            < 0 => Enumerable.Range(0, stops.Count).MinBy(index => float.Abs(stops[index].X - current.Primary.Left)),
            var exact => exact,
        };
        int delta = right ? 1 : -1;
        int nextLine = current.Line + (Paragraph.DirectionAt(Lines[current.Line].Start) is TextDirection.RightToLeft ? -delta : delta);
        return (FindNext(stops, at + delta, current.Primary.Left)
            || Some(nextLine).Filter(line => line >= 0 && line < Lines.Count).Map(VisualStops)
                .Bind(neighbor => FindNext(neighbor, right ? 0 : neighbor.Count - 1, sameLineX: null))).IfNone((sourceOffset, affinity));

        Option<(int Offset, CaretAffinity Affinity)> FindNext(List<(int Offset, CaretAffinity Affinity, float X, bool Inked)> list, int start, float? sameLineX) {
            bool inked = false;
            for (int index = start; index >= 0 && index < list.Count; index += delta) {
                (int offset, CaretAffinity side, float x, _) = list[index];
                int mapped = Paragraph.ToSource(offset);
                inked |= right ? list[index].Inked : index + 1 < list.Count && list[index + 1].Inked;
                if ((mapped != sourceOffset || (side != affinity && x != sameLineX))
                    && (!byWord || (inked && Paragraph.WordBoundaries.AsSpan().BinarySearch(mapped) >= 0)))
                    return (mapped, side);
            }

            return None;
        }
    }

    private List<(int Offset, CaretAffinity Affinity, float X, bool Inked)> VisualStops(int lineIndex) {
        TextLine line = Lines[lineIndex];
        ReadOnlySpan<int> boundaries = Paragraph.DisplayBoundaries;
        bool lineRtl = Paragraph.DirectionAt(line.Start) is TextDirection.RightToLeft;
        List<(int Offset, CaretAffinity Affinity, float X, bool Inked)> stops = [];
        bool prevRtl = lineRtl;
        foreach ((GlyphRun run, float x) in line.Runs.AsEnumerable().Where(static held => held.Run.Kind is not RunKind.Ellipsis).OrderBy(static held => held.X)) {
            int limit = int.Min(run.End, line.ContentEnd);
            if (run.Start >= limit)
                continue;
            bool runRtl = run.Direction is TextDirection.RightToLeft;
            int first = boundaries.UpperBound(run.Start - 1);
            int last = boundaries.UpperBound(limit) - 1;
            for (int step = 0; step <= last - first; step++) {
                int place = runRtl ? last - step : first + step;
                int offset = boundaries[place];
                (int Offset, CaretAffinity Affinity, float X, bool Inked) candidate = (offset, offset == limit ? CaretAffinity.Trailing : CaretAffinity.Leading, x + run.Caret(offset),
                    step > 0 && !Paragraph.DisplayText.AsSpan((runRtl ? offset : boundaries[place - 1])..(runRtl ? boundaries[place + 1] : offset)).IsWhiteSpace());
                if (step is 0 && stops.Count > 0 && stops[^1].X == candidate.X) {
                    if (prevRtl == runRtl ? stops[^1].Offset == offset && candidate.Affinity is CaretAffinity.Leading : prevRtl != lineRtl && runRtl == lineRtl)
                        stops[^1] = candidate with { Inked = stops[^1].Inked };
                } else
                    stops.Add(candidate);
            }

            prevRtl = runRtl;
        }

        if (stops.Count is 0)
            stops.Add((line.Start, CaretAffinity.Leading, CaretAtDisplay(line.Start, CaretAffinity.Leading).Primary.Left, false));
        return stops;
    }

    internal bool Rises(int start, int end)
        => (Caret(start), Caret(end, CaretAffinity.Trailing)) switch {
            var (first, last) when first.Line == last.Line => last.Primary.Left > first.Primary.Left,
            _ => DirectionAt(start) is TextDirection.LeftToRight,
        };

    // --- [POINTS]

    public Option<int> CharacterAt(SKPoint at) => Hit(at).Character;

    public Option<int> GroupAt(SKPoint at)
        => Groups.IsEmpty ? None : CharacterAt(at).Bind(Paragraph.GroupAt);

    private (int Offset, CaretAffinity Affinity, Option<int> Character) Hit(SKPoint at) {
        if (Lines.IsEmpty)
            return (0, CaretAffinity.Leading, None);
        TextLine line = Lines[int.Min(_lineBottoms.Value.UpperBound(at.Y), Lines.Count - 1)];
        (int offset, CaretAffinity affinity, bool trailing, Option<int> over) = line.Hit(at.X, Paragraph);
        return (TextBoundaries.Nearest(Paragraph.GraphemeBoundaries, Paragraph.ToSource(offset), after: trailing), affinity,
            over.Filter(_ => at.Y >= line.Top && at.Y < line.Bottom).Map(place => TextBoundaries.Nearest(Paragraph.GraphemeBoundaries, Paragraph.ToSource(place))));
    }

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
        => Lines.IsEmpty ? TextBoundaries.ParagraphAt(Text, offset) : Lines[Caret(offset, affinity).Line].Range;

    public (int Start, int End) WordRange(int offset) => TextBoundaries.Around(Paragraph.WordBoundaries, TextSelection.Clamp(Text, offset));

    public (int Start, int End) CharacterRange(int offset) => TextBoundaries.Around(Paragraph.GraphemeBoundaries, offset);

    internal TextDirection DirectionAt(int offset) => Paragraph.DirectionAt(Paragraph.ToDisplay(offset));
}
