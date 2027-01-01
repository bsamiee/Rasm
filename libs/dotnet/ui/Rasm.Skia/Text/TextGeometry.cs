using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Text;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class TextGeometry {
    private readonly SKPoint _origin;
    private readonly NodePlace _place;

    internal TextLayout Set { get; }
    internal int Start { get; }
    internal int End => Start + Set.Text.Length;
    public Seq<(int Start, int End, SKRect Bounds)> VisualLines { get; }

    internal TextGeometry(TextLayout set, SKPoint origin, NodePlace place, int start = 0) {
        (Set, Start, _origin, _place) = (set, start, origin, place);
        VisualLines = set.Lines.Map(line => (start + line.Range.Start, start + line.Range.End, ToPane(line.Bounds)));
    }

    internal static Option<TextGeometry> Of(PaneTree tree, LayoutNode.Text node, TextLayout set, int start = 0)
        => tree.At(node.Path).Map(placed => new TextGeometry(set, placed.Frame.Location + node.Origin, placed.Place, start));

    private SKRect ToPane(SKRect local) => _place.Transform.MapRect(NodePlace.Absolute(local, _origin));

    private TextCaret Placed(TextCaret caret)
        => caret with {
            Offset = Start + caret.Offset,
            Primary = ToPane(caret.Primary),
            Secondary = caret.Secondary.Map(ToPane),
            Baseline = _place.Transform.MapPoint(new SKPoint(caret.Primary.Left, caret.Baseline) + _origin).Y,
        };

    // --- [POINTS]

    public Option<TextCaret> CaretAt(SKPoint at) => ToText(at).Map(point => Placed(Set.Caret(point)));
    public Option<int> CharacterAt(SKPoint at) => _place.Unclipped(at) ? ToText(at).Bind(Set.CharacterAt).Map(index => Start + index) : None;

    internal static Option<(TextGeometry Text, TextCaret Caret)> Nearest(Seq<TextGeometry> texts, SKPoint at) {
        Option<TextGeometry> nearest = texts is [var only] ? Some(only) : Optional(texts.AsEnumerable()
            .Where(text => text.ToText(at).IsSome)
            .MinBy(text => text.VisualLines.IsEmpty ? Distance(text.CaretAt(text.Start).Primary) : text.VisualLines.AsEnumerable().Min(line => Distance(line.Bounds))));
        return nearest.Bind(text => text.CaretAt(at).Map(caret => (text, caret)));

        (float Down, float Across) Distance(SKRect frame) => (Outside(frame.Top, frame.Bottom, at.Y), Outside(frame.Left, frame.Right, at.X));

        static float Outside(float low, float high, float at) => float.Max(0f, float.Max(low - at, at - high));
    }

    private Option<SKPoint> ToText(SKPoint at) => _place.Local(at).Map(point => point - _origin).Filter(static point => Figure.Placeable(point));

    // --- [RANGES]

    public TextCaret CaretAt(int offset, CaretAffinity affinity = CaretAffinity.Leading) => Placed(Set.Caret(offset - Start, affinity));
    public Seq<SKRect> SelectionRects(int start, int end) => Set.Selection(start - Start, end - Start).Map(ToPane).Strict();
    public SKRect FirstVisualLine(int start, int end) => ToPane(Set.FirstLine(start - Start, end - Start));

    public SKRect CharacterBounds(int character) {
        (int start, int end) = Set.CharacterRange(character - Start);
        return ToPane(Set.FirstLine(start, end));
    }

    public (int Start, int End) LineRange(int offset, CaretAffinity affinity = CaretAffinity.Leading)
        => Shifted(Set.LineRange(offset - Start, affinity));

    public (int Start, int End) WordRange(int offset) => Shifted(Set.WordRange(offset - Start));

    public Seq<(int Start, int End)> VisibleRanges(SKRect viewport) {
        return viewport is not { Width: > 0f, Height: > 0f } ? [] : toSeq(VisualLines.Map(static (line, index) => (Line: line, Index: index))
            .Filter(held => Visible(held.Line.Bounds)).Bind(held => Set.Truncated && held.Index == Set.Lines.Count - 1
                ? Set.Boxes.Filter(box => Start + box.Range.Start >= held.Line.Start && Visible(ToPane(box.Box)))
                    .Map(box => (held.Index, Start: Start + box.Range.Start, End: Start + box.Range.End))
                : Seq((held.Index, held.Line.Start, held.Line.End)))
            .Segment(static (current, previous, _) => current.Index > previous.Index + 1 || (current.Index == previous.Index && current.Start > previous.End))
            .Select(static rows => (rows[0].Start, rows[^1].End))).Strict();

        bool Visible(SKRect bounds) => bounds switch {
            { Width: 0f } => bounds.IntersectsWithInclusive(viewport) && bounds.Bottom > viewport.Top && bounds.Top < viewport.Bottom,
            { Height: 0f } => bounds.IntersectsWithInclusive(viewport) && bounds.Right > viewport.Left && bounds.Left < viewport.Right,
            _ => bounds.IntersectsWith(viewport),
        };
    }

    private (int Start, int End) Shifted((int Start, int End) range) => (Start + range.Start, Start + range.End);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LineNumbers {
    internal static Func<Option<int>, View> Of(int count, CultureInfo culture) {
        View widest = new View.Text(culture.Figure(count)) { Style = ElementStyle.None with { Opacity = Fraction.MinValue } };
        return number => new View.Layers(widest,
            new View.Flex(PhysicalAxis.Horizontal, number.Map(at => (View)new View.Text(culture.Figure(at))).ToSeq()) { Align = UnitPoint.Trailing }.Grown());
    }
}
