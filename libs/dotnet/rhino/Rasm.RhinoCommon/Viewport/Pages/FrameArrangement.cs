using Rasm.RhinoCommon.Documents;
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

    internal Vector3d Shift(BoundingBox frame, BoundingBox target, FrameAlignment down)
        => (target.PointAt(_fraction, down._fraction, 0d) - frame.PointAt(_fraction, down._fraction, 0d)) with { Z = 0d };
}

[SmartEnum]
public sealed partial class PaperAxis {
    public static readonly PaperAxis Horizontal = new(Vector3d.XAxis);
    public static readonly PaperAxis Vertical = new(Vector3d.YAxis);

    private readonly Vector3d _direction;

    public Vector3d Along(Vector3d offset) => _direction * (offset * _direction);
}

public closed record FrameArrangement {
    public sealed record Grid(Seq<Seq<Guid>> Rows, FrameAlignment Across, FrameAlignment Down) : FrameArrangement {
        public Vector2d Gutter { get; init; }
    }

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
            Grid { Rows: var rows, Across: var across, Down: var down, Gutter: var gutter } => Cells(region, rows, gutter)
                .Choose(cell => frames.Find(cell.Item).Map(frame => (Id: cell.Item, Offset: across.Shift(frame, cell.Cell, down)))),
            Align { Ids: var ids, Axis: var axis, Alignment: var alignment } =>
                ids.Choose(id => frames.Find(id).Map(frame => (Id: id, Offset: axis.Along(alignment.Shift(frame, region))))),
            Distribute { Ids: var ids, Axis: var axis } => Spaced(axis.Along(region.Diagonal), ids.Choose(id => frames.Find(id)
                .Map(frame => (Id: id, Origin: axis.Along(region.Min - frame.Min), Width: axis.Along(frame.Diagonal)))).Strict()),
        };

    public static BoundingBox Field((UnitsNet.Length Left, UnitsNet.Length Bottom, UnitsNet.Length Right, UnitsNet.Length Top) field, LengthUnit page)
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

    public static Seq<(TItem Item, BoundingBox Cell)> Cells<TItem>(BoundingBox region, Seq<Seq<TItem>> rows, Vector2d gutter = default)
        => rows.IsEmpty ? [] : GridCells(region, rows, gutter, (region.Diagonal.Y - gutter.Y * (rows.Count - 1d)) / rows.Count);

    private static Seq<(TItem Item, BoundingBox Cell)> GridCells<TItem>(BoundingBox region, Seq<Seq<TItem>> rows, Vector2d gutter, double height)
        => rows.Map((row, index) => row.IsEmpty
            ? Seq<(TItem, BoundingBox)>()
            : RowCells(row, region, region.Max.Y - index * (height + gutter.Y),
                (region.Diagonal.X - gutter.X * (row.Count - 1d)) / row.Count, height, gutter.X)).Flatten();

    private static Seq<(TItem Item, BoundingBox Cell)> RowCells<TItem>(Seq<TItem> row, BoundingBox region, double top, double width, double height, double gutter)
        => row.Map((item, index) => {
            double left = region.Min.X + index * (width + gutter);
            return (Item: item, Cell: new BoundingBox(left, top - height, region.Min.Z, left + width, top, region.Max.Z));
        });

    internal Fin<Unit> Validate(BoundingBox region)
        => Fault.Unless(region.IsValid && region.Diagonal is { X: > 0d, Y: > 0d }, RhinoReason.OutOfRange, region)
            .Bind(_ => this switch {
                Grid { Rows: var rows, Gutter: var gutter } => Fault.Unless(
                    gutter.IsValid && gutter.X >= 0d && gutter.Y >= 0d
                    && (rows.Count - 1d) * gutter.Y < region.Diagonal.Y
                    && rows.ForAll(row => (row.Count - 1d) * gutter.X < region.Diagonal.X), RhinoReason.OutOfRange, gutter),
                Align or Distribute => unit,
            });

    private static Seq<(Guid Id, Vector3d Offset)> Spaced(Vector3d extent, Seq<(Guid Id, Vector3d Origin, Vector3d Width)> rows) {
        Vector3d gap = rows.Fold(extent, static (free, row) => free - row.Width) / (rows.Count + 1d);
        return rows.Zip(rows.Scan(gap, (start, row) => start + row.Width + gap), static (row, start) => (row.Id, Offset: row.Origin + start));
    }
}
