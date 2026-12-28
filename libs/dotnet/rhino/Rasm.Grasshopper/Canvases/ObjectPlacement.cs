using System.Globalization;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Snap;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ObjectPlacement {
    internal PlacementRule Rule { get; }

    private ObjectPlacement(PlacementRule rule) => Rule = rule;

    public Nomen Nomen => Rule.Nomen;

    // --- [KINDS]

    public static ObjectPlacement Level { get; } = new(new PlacementRule.Level());

    public static ObjectPlacement Tidy { get; } = new(new PlacementRule.Tidy());

    public static ObjectPlacement Layered { get; } = new(new PlacementRule.Layered());

    public static ObjectPlacement Align(Orientation axis, float edge, Option<float> coordinate = default) => new(new PlacementRule.Align(axis, edge, coordinate));

    public static ObjectPlacement Space(Orientation axis, Option<int> gap = default) => new(new PlacementRule.Space(axis, gap));

    public static ObjectPlacement Within(RectangleF bounds) => new(new PlacementRule.Frame(bounds));

    public static ObjectPlacement SnapTo(SnapSpace snaps, Option<double> cutoff = default)
        => new(new PlacementRule.Grid(snaps, cutoff.ForAll(static reach => reach >= 0d)
            ? cutoff.IfNone(double.MaxValue) : throw new ArgumentOutOfRangeException(nameof(cutoff), cutoff, message: null)));

    internal static Seq<Func<SnappingSettings, ObjectPlacement>> Usual { get; } =
        LayoutAxes.All.Bind(static axis => PlacementRule.Sides.Map(edge => fun((SnappingSettings _) => Align(axis, edge))))
            + LayoutAxes.All.Bind(static axis => Seq(
                fun((SnappingSettings _) => Space(axis)),
                fun((SnappingSettings settings) => Space(axis, axis.Gap(settings)))))
            + Seq(fun(static (SnappingSettings _) => Level), fun(static (SnappingSettings _) => Tidy), fun(static (SnappingSettings _) => Layered));

    // --- [ARRANGEMENT]

    public static Seq<(IDocumentObject Object, PointF Pivot)> Arranged(Document document, Seq<IDocumentObject> objects, Seq<ObjectPlacement> placements, SnappingSettings settings)
        => PlacementRule.Arranged(document, objects, placements.Map(static placement => placement.Rule).Strict(), settings);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LayoutAxes {
    internal static Seq<Orientation> All { get; } = toSeq(Enum.GetValues<Orientation>()).Strict();

    extension(Orientation axis) {
        public Orientation Across => axis is Orientation.Horizontal ? Orientation.Vertical : Orientation.Horizontal;

        public string Adverb => axis is Orientation.Horizontal ? "horizontally" : "vertically";

        public float Coordinate(PointF point) => axis is Orientation.Horizontal ? point.X : point.Y;

        public PointF WithCoordinate(PointF point, float coordinate)
            => axis is Orientation.Horizontal ? new(coordinate, point.Y) : new(point.X, coordinate);

        public float Extent(SizeF size) => axis is Orientation.Horizontal ? size.Width : size.Height;

        public SizeF Offset(float distance) => axis is Orientation.Horizontal ? new(distance, 0f) : new(0f, distance);

        public SizeF Along(SizeF offset) => axis.Offset(axis.Extent(offset));

        public float Span(RectangleF box) => axis.Extent(box.Size);

        public float Edge(RectangleF box, float fraction)
            => float.FusedMultiplyAdd(axis.Span(box), fraction, axis.Coordinate(box.Location));

        public PointF Landed(PointF pivot, RectangleF bounds, float fraction, double coordinate)
            => axis.WithCoordinate(pivot, float.CreateSaturating(axis.Coordinate(pivot) + (coordinate - axis.Edge(bounds, fraction))));

        public RectangleF Spanning(RectangleF box, float low, float high)
            => axis is Orientation.Horizontal ? RectangleF.FromSides(low, box.Top, high, box.Bottom) : RectangleF.FromSides(box.Left, low, box.Right, high);

        public float Delta(SnappingAction action) => axis is Orientation.Horizontal ? action.ΔX : action.ΔY;

        public (bool Low, bool High) Sides(ResizingFrame frame)
            => axis is Orientation.Horizontal ? (frame.ResizeLeftEdge, frame.ResizeRightEdge) : (frame.ResizeTopEdge, frame.ResizeBottomEdge);

        public SnappingRule Spacing => axis is Orientation.Horizontal ? SnappingRule.SpaceHorizontalGaps : SnappingRule.SpaceVerticalGaps;

        public Option<SnappingRule> Aligning(float edge)
            => (axis, edge) switch {
                (Orientation.Horizontal, <= 0f) => SnappingRule.AlignLeftEdges,
                (Orientation.Horizontal, 0.5f) => SnappingRule.AlignMiddles,
                (Orientation.Horizontal, >= 1f) => SnappingRule.AlignRightEdges,
                (Orientation.Vertical, <= 0f) => SnappingRule.AlignTopEdges,
                (Orientation.Vertical, >= 1f) => SnappingRule.AlignBottomEdges,
                _ => None,
            };

        public int Gap(SnappingSettings settings)
            => axis is Orientation.Horizontal ? settings.HorizontalGapSize : settings.VerticalGapSize;

        public bool SpacesGaps(SnappingSettings settings)
            => axis is Orientation.Horizontal ? settings.SpaceHorizontalGaps : settings.SpaceVerticalGaps;

        public Nomen Alignment(float edge, string verb) {
            (string first, string middle, string last) = axis is Orientation.Horizontal ? ("left", "center", "right") : ("top", "middle", "bottom");
            string side = edge switch {
                <= 0f => first,
                >= 1f => last,
                0.5f => middle,
                _ => string.Create(CultureInfo.InvariantCulture, $"{edge:P0}"),
            };
            return new($"{verb} {CultureInfo.InvariantCulture.TextInfo.ToTitleCase(side)}", $"{verb} the selected objects to {side}.");
        }
    }
}
