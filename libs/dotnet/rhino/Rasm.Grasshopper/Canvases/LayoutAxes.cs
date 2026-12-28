using System.Globalization;
using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;

namespace Rasm.Grasshopper.Canvases;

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
