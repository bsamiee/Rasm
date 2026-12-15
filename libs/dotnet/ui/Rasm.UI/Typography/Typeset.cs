using System.Collections.Generic;
using System.Diagnostics.CodeAnalysis;
using System.Runtime.InteropServices;
using HarfBuzzSharp;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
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
        from units in Typesetting.Position(paragraph.Passage.Shaping.HarfBuzzFont(run.Run.Typeface), OpenTypeMetricsTag.CapHeight)
        select units * Typesetting.PerUnit(run.Run.Typeface, run.Run.FontSize));

    internal Paragraph Paragraph => paragraph;
    internal TextBlock Source => paragraph.Source;
    internal float Width => width;
    internal Seq<Line> Lines => lines;
    internal bool Truncated => truncated;
    internal SKSize Size { get; } = new(lines.Fold(0f, static (widest, line) => float.MaxNumber(widest, line.Width)), lines.Last.Map(static line => line.Y + line.Metrics.Height).IfNone(0f));
    internal Map<int, Seq<(Slice<int> Text, SKRect Bounds)>> Parts { get; } = (
        from line in lines
        from held in line.Runs
        where held.Run.Kind is FontRunKind.Normal
        from head in held.Run.Style.Part.ToSeq()
        select (Head: head, Laid: (held.Run.Text, Bounds: SKRect.Create(held.X, line.Y, held.Run.Width, line.Metrics.Height))))
        .Fold(Map<int, Seq<(Slice<int> Text, SKRect Bounds)>>(), static (parts, run) => parts.AddOrUpdate(run.Head, Some: laid => laid.Add(run.Laid), None: () => [run.Laid]));

    internal SKRect Overhang => Overhung(_bounds.Value);

    private SKRect Overhung(SKRect bounds) => new(float.Max(0f, -bounds.Left), float.Max(0f, -bounds.Top), float.Max(0f, bounds.Right - Size.Width), float.Max(0f, bounds.Bottom - Size.Height));

    internal Option<float> At(Baseline baseline)
        => from line in Lines.Skip(baseline.Line.GetOffset(Lines.Count)).Head
           from rise in baseline.Rise == Fraction.MinValue ? Some(0f) : _capHeight.Value.Map(cap => cap * (float)baseline.Rise)
           select line.Y + line.Metrics.Baseline - rise;

    internal Option<int> PartAt(SKPoint local)
        => from _ in Some(unit).Filter(_ => !Parts.IsEmpty)
           let over = HitTest(local).OverCodePointIndex
           where over >= 0
           from head in ((TextStyle)Source.GetStyleAtOffset(over + 1)).Part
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
               from cluster in toSeq(stops.AsEnumerable().Window(2, pair => (Start: pair[0], End: pair[1], X1: held.X + held.Run.Caret(pair[0]), X2: held.X + held.Run.Caret(pair[1]))))
                   .Find(cluster => x >= float.Min(cluster.X1, cluster.X2) && x < float.Max(cluster.X1, cluster.X2))
               let leads = (x < float.Lerp(cluster.X1, cluster.X2, 0.5f)) == (held.Run.Direction is TextDirection.LTR)
               select (leads || held.Run.Text[cluster.Start - held.Run.Text.Start] is '\n' ? cluster.Start : cluster.End, cluster.Start);

        private Option<(int Index, int Over)> Beside(float x)
            => Runs.AsEnumerable().Where(static held => held.Run.Kind is not FontRunKind.Ellipsis)
                .Select(held => (Index: (x < held.X) == (held.Run.Direction is TextDirection.LTR) ? held.Run.Text.Start : held.Run.End, X: x < held.X ? held.X : held.X + held.Run.Width))
                .OrderBy(edge => MathF.Abs(edge.X - x)).Select(static edge => Some((edge.Index, -1))).FirstOrDefault();

        internal static (float Baseline, float Height) Measure(IEnumerable<Run> runs) {
            (float baseline, float descent) = runs.Aggregate((Baseline: 0f, Descent: 0f), static (held, run) => {
                float leading = ((run.Metrics.Descent - run.Metrics.Ascent) * (run.Style.LineHeight - 1f) + run.Metrics.Leading) / 2f;
                return (float.MaxNumber(held.Baseline, -run.Metrics.Ascent + run.Rise + leading), float.MaxNumber(held.Descent, run.Metrics.Descent - run.Rise + leading));
            });
            return (baseline, baseline + descent);
        }
    }
}
