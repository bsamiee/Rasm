using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TextLine {
    internal TextLine(Seq<(GlyphRun Run, float X)> runs, int start, int end, int contentEnd) => (Runs, Start, End, ContentEnd) = (runs, start, end, contentEnd);

    public Seq<(GlyphRun Run, float X)> Runs { get; }
    public (int Start, int End) Range { get; internal init; }
    public float Top { get; internal init; }
    public float Width { get; internal init; }
    public float Baseline { get; internal init; }
    public float Height { get; internal init; }
    public bool HardBreak { get; internal init; }
    public float Bottom => Top + Height;

    internal int Start { get; }
    internal int End { get; }
    internal int ContentEnd { get; }

    public SKRect Box((GlyphRun Run, float X) held) => SKRect.Create(held.X, Top, held.Run.Width, Height);

    internal TextHit Hit(float x, Paragraph paragraph)
        => (Over(x, paragraph) || Beside(x)).Map(hit => {
            int point = int.Min(hit.Index, ContentEnd);
            CaretAffinity affinity = hit.Trailing || (point == End && !HardBreak) ? CaretAffinity.Trailing : CaretAffinity.Leading;
            return new TextHit(point, hit.Trailing, affinity, 0) { Character = hit.Over };
        }).IfNone(() => new TextHit(Start, Trailing: false, CaretAffinity.Leading, 0));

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
