using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Viewport.Pages;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class FrameAlignment {
    public static readonly FrameAlignment Start = new(0d);
    public static readonly FrameAlignment Center = new(0.5d);
    public static readonly FrameAlignment End = new(1d);

    private readonly double _fraction;

    public Vector3d Shift(BoundingBox frame, BoundingBox target) => target.PointAt(_fraction, _fraction, _fraction) - frame.PointAt(_fraction, _fraction, _fraction);
}

[SmartEnum]
public sealed partial class PaperAxis {
    public static readonly PaperAxis Horizontal = new(Vector3d.XAxis);
    public static readonly PaperAxis Vertical = new(Vector3d.YAxis);

    private readonly Vector3d _direction;

    public Vector3d Along(Vector3d offset) => _direction * (offset * _direction);
}

public closed record FrameArrangement {
    public sealed record Grid(Seq<Seq<Guid>> Rows, FrameAlignment Across, FrameAlignment Down) : FrameArrangement;

    public sealed record Align(Seq<Guid> Ids, PaperAxis Axis, FrameAlignment Alignment) : FrameArrangement;

    public sealed record Distribute(Seq<Guid> Ids, PaperAxis Axis) : FrameArrangement;

    // --- [MEMBERS]

    public Seq<Guid> Members
        => this switch {
            Grid { Rows: var rows } => rows.Flatten(),
            Align { Ids: var ids } => ids,
            Distribute { Ids: var ids } => ids,
        };

    // --- [SOLVER]

    public Seq<(Guid Id, Vector3d Offset)> Offsets(BoundingBox region, HashMap<Guid, BoundingBox> frames)
        => this switch {
            Grid { Rows: var rows, Across: var across, Down: var down } => Cells(region, rows).Choose(cell => frames.Find(cell.Item).Map(frame => (Id: cell.Item, Offset:
                PaperAxis.Horizontal.Along(across.Shift(frame, cell.Cell)) + PaperAxis.Vertical.Along(down.Shift(frame, cell.Cell))))),
            Align { Ids: var ids, Axis: var axis, Alignment: var alignment } => ids.Choose(id => frames.Find(id).Map(frame => (Id: id, Offset: axis.Along(alignment.Shift(frame, region))))),
            Distribute { Ids: var ids, Axis: var axis } => Spaced(axis, region, ids.Choose(id => frames.Find(id).Map(frame => (Id: id, Frame: frame)))),
        };

    public static BoundingBox Field(PaperRectangle field, LengthUnit page)
        => new(Quantities.As(field.Left, page), Quantities.As(field.Bottom, page), 0d, Quantities.As(field.Right, page), Quantities.As(field.Top, page), 0d);

    public static BoundingBox Clear(BoundingBox field, BoundingBox keepOut)
        => BoundingBox.Intersection(field, new BoundingBox(keepOut.Min.X, keepOut.Min.Y, field.Min.Z, keepOut.Max.X, keepOut.Max.Y, field.Max.Z)) switch {
            { IsValid: true } overlap => toSeq(PaperAxis.Items)
                .Bind(axis => Seq(
                    new BoundingBox(field.Min, field.Max - axis.Along(field.Max - overlap.Min)),
                    new BoundingBox(field.Min + axis.Along(overlap.Max - field.Min), field.Max)))
                .MaxBy(static box => box.Diagonal.X * box.Diagonal.Y),
            _ => field,
        };

    public static Seq<(TItem Item, BoundingBox Cell)> Cells<TItem>(BoundingBox region, Seq<Seq<TItem>> rows)
        => rows.Map((row, r) => row.Map((item, c) => (Item: item, Cell: new BoundingBox(
            region.PointAt((double)c / row.Count, 1d - (r + 1d) / rows.Count, 0d), region.PointAt((c + 1d) / row.Count, 1d - (double)r / rows.Count, 1d))))).Flatten();

    private static Seq<(Guid Id, Vector3d Offset)> Spaced(PaperAxis axis, BoundingBox region, Seq<(Guid Id, BoundingBox Frame)> rows) {
        Vector3d gap = rows.Fold(axis.Along(region.Diagonal), (free, row) => free - axis.Along(row.Frame.Diagonal)) / (rows.Count + 1);
        return rows.Zip(rows.Scan(gap, (start, row) => start + axis.Along(row.Frame.Diagonal) + gap), (row, start) => (row.Id, Offset: axis.Along(region.Min - row.Frame.Min) + start));
    }
}
