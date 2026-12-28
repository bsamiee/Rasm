using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Text;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct LineGeometry(float Columns, float LineHeight, float Padding) {
    public static LineGeometry Measure(BuildContext context, TypeRole role, float reservedWidth = 0f, float padding = 0f) {
        SolvedType type = context.Theme.Typed(role);
        string sample = role == TypeRole.Code ? "0" : "0n";
        SKSize advance = context.Theme.Host.Fonts.Layout([sample], type.TextStyle, context.Format.Culture).Size;
        float columns = float.IsFinite(context.Width) && context.Width > 0f && advance.Width > 0f
            ? float.Max(1f, (context.Width - reservedWidth) * sample.Length / advance.Width) : float.PositiveInfinity;
        return new(columns, float.Max(1f, advance.Height), padding);
    }

    public float Height(int units) => float.Max(1f, float.Ceiling(units / Columns)) * LineHeight + Padding;
}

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
        _lines = new(() => set.Lines.Map(line => (start + line.Range.Start, start + line.Range.End, ToPane(line.Bounds))).Strict());
    }

    internal static Option<TextGeometry> Of(PaneTree tree, LayoutNode.Text node, TextLayout set, int start = 0)
        => tree.At(node.Path).Map(placed => new TextGeometry(set, placed.Frame.Location + node.Origin, placed.Place, start));

    private SKRect ToPane(SKRect local) => _place.Transform.MapRect(NodePlace.Absolute(local, _origin));

    // --- [POINTS]

    public Option<TextCaret> CaretAt(SKPoint at) => ToText(at).Map(point => Placed(Set.Caret(point)));

    public Option<int> CharacterAt(SKPoint at) => ToText(at).Bind(point => Set.CharacterAt(point)).Map(index => Start + index);

    private Option<SKPoint> ToText(SKPoint at) => _place.Local(at).Map(point => point - _origin).Filter(static point => Figure.Placeable(point));

    internal static Option<(TextGeometry Text, TextCaret Caret)> Nearest(Seq<TextGeometry> texts, SKPoint at) {
        return toSeq(texts.OrderBy(Distance)).Choose(text => text.CaretAt(at).Map(caret => (text, caret))).Head;

        (float Down, float Across) Distance(TextGeometry text) {
            SKRect frame = text.ToPane(SKRect.Create(text.Set.Size));
            return (Outside(frame.Top, frame.Bottom, at.Y), Outside(frame.Left, frame.Right, at.X));
        }

        static float Outside(float low, float high, float at) => float.Max(0f, float.Max(low - at, at - high));
    }

    // --- [RANGES]

    public TextCaret CaretAt(int offset, CaretAffinity affinity = CaretAffinity.Leading) => Placed(Set.Caret(offset - Start, affinity));

    private TextCaret Placed(TextCaret caret)
        => caret with {
            Offset = Start + caret.Offset,
            Primary = ToPane(caret.Primary),
            Secondary = caret.Secondary.Map(ToPane),
            Baseline = _place.Transform.MapPoint(new SKPoint(caret.Primary.Left, caret.Baseline) + _origin).Y,
        };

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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class LineNumbers {
    public static Func<Option<int>, View> Of(int count, CultureInfo culture) {
        View widest = new View.Text(culture.Figure(count)) { Style = ElementStyle.None with { Opacity = Fraction.MinValue } };
        return number => new View.Layers(widest,
            new View.Flex(PhysicalAxis.Horizontal, number.Map(at => (View)new View.Text(culture.Figure(at))).ToSeq()) { Align = UnitPoint.Trailing }.Grown());
    }
}
