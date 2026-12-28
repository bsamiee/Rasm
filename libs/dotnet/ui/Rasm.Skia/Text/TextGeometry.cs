using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Mounting;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Text;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class TextGeometry {
    private readonly SKPoint _origin;
    private readonly NodePlace _place;
    private readonly Lazy<Seq<(int Start, int End, SKRect Bounds)>> _lines;

    internal TextLayout Set { get; }
    internal int Start { get; }
    internal int End => Start + Set.Text.Length;

    public Seq<(int Start, int End, SKRect Bounds)> VisualLines => _lines.Value;

    private TextGeometry(TextLayout set, SKPoint origin, NodePlace place, int start) {
        (Set, Start, _origin, _place) = (set, start, origin, place);
        _lines = new(() => set.Lines.Map(line => {
            Seq<SKRect> boxes = line.Runs.Map(line.Box);
            return (start + line.Range.Start, start + line.Range.End, ToPane(boxes.Head.Map(box => boxes.Tail.Fold(box, SKRect.Union))
                .IfNone(() => SKRect.Create(set.Caret(line.Range.Start).Primary.Left, line.Top, 0f, line.Height))));
        }).Strict());
    }

    internal static Option<TextGeometry> Of(PaneTree tree, LayoutNode.Text node, TextLayout set, int start = 0)
        => tree.At(node.Path).Map(placed => new TextGeometry(set, placed.Frame.Location + node.Origin, placed.Place, start));

    private SKRect ToPane(SKRect local) => _place.Transform.MapRect(NodePlace.Absolute(local, _origin));

    // --- [POINTS]

    public Option<TextHit> HitTest(SKPoint at)
        => _place.Local(at).Map(point => point - _origin).Filter(InputCoordinates.IsFinite).Map(Set.Hit)
            .Map(hit => hit with { Offset = Start + hit.Offset, Character = hit.Character.Map(index => Start + index) });

    internal static Option<(TextGeometry Text, TextHit Hit)> Nearest(Seq<TextGeometry> texts, SKPoint at) {
        return toSeq(texts.OrderBy(Distance)).Choose(text => text.HitTest(at).Map(hit => (text, hit))).Head;

        (float Down, float Across) Distance(TextGeometry text) {
            SKRect frame = text.ToPane(SKRect.Create(text.Set.Size));
            return (Outside(frame.Top, frame.Bottom, at.Y), Outside(frame.Left, frame.Right, at.X));
        }

        static float Outside(float low, float high, float at) => float.Max(0f, float.Max(low - at, at - high));
    }

    // --- [RANGES]

    public TextCaret CaretAt(int offset, CaretAffinity affinity = CaretAffinity.Leading) {
        TextCaret caret = Set.Caret(offset - Start, affinity);
        return caret with {
            Primary = ToPane(caret.Primary),
            Secondary = caret.Secondary.Map(ToPane),
            Baseline = _place.Transform.MapPoint(new SKPoint(caret.Primary.Left, caret.Baseline) + _origin).Y,
        };
    }

    public Seq<SKRect> SelectionRects(int start, int end) => Set.Selection(start - Start, end - Start).Map(ToPane).Strict();

    public SKRect FirstVisualLine(int start, int end) => ToPane(Set.FirstLine(start - Start, end - Start));

    public SKRect CharacterBounds(int character)
        => FirstVisualLine(character, Start + Set.CharacterRange(character - Start).End);

    public (int Start, int End) LineRange(int offset, CaretAffinity affinity = CaretAffinity.Leading)
        => Shifted(Set.LineRange(offset - Start, affinity));

    public (int Start, int End) WordRange(int offset) => Shifted(Set.WordRange(offset - Start));

    private (int Start, int End) Shifted((int Start, int End) range) => (Start + range.Start, Start + range.End);

    public Seq<(int Start, int End)> VisibleRanges(SKRect viewport)
        => viewport.IsEmpty ? [] : toSeq(VisualLines.AsEnumerable().Index()
            .Where(line => line.Item.Bounds is { Width: 0f } caret
                ? caret.IntersectsWithInclusive(viewport) && caret.Bottom > viewport.Top && caret.Top < viewport.Bottom
                : line.Item.Bounds.IntersectsWith(viewport))
            .Select(static (line, index) => (Gap: line.Index - index, line.Item.Start, line.Item.End))
            .GroupAdjacent(static range => range.Gap, static (_, rows) => (rows[0].Start, rows[^1].End))).Strict();
}
