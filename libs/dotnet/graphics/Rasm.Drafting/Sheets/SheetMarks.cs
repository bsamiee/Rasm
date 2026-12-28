using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;

namespace Rasm.Drafting.Sheets;

// --- [TYPES] ---------------------------------------------------------------------------

public enum LabelAnchor {
    Center,
    Left,
}

public sealed record SheetMarks(
    Seq<(LineWidth Width, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points)> Strokes = default,
    Seq<(string Text, (UnitsNet.Length X, UnitsNet.Length Y) At, UnitsNet.Length Height, LabelAnchor Anchor)> Labels = default,
    Seq<(HatchFill Fill, SheetBounds Area)> Fills = default) {
    public SheetMarks Moved(UnitsNet.Length x, UnitsNet.Length y)
        => new(
            Strokes.Map(stroke => (stroke.Width, stroke.Points.Map(point => (point.X + x, point.Y + y)).Strict())).Strict(),
            Labels.Map(label => (label.Text, (label.At.X + x, label.At.Y + y), label.Height, label.Anchor)).Strict(),
            Fills.Map(fill => (fill.Fill, fill.Area.Moved(x, y))).Strict());

    public static SheetMarks operator +(SheetMarks left, SheetMarks right) => new(left.Strokes + right.Strokes, left.Labels + right.Labels, left.Fills + right.Fills);
}
