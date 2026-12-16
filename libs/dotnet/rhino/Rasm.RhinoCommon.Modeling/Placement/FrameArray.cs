using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Station(double Parameter, double Normalized, Plane Frame);

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record FrameArray {
    public sealed record Through(Seq<Plane> At) : FrameArray;

    public sealed record Linear(Plane Start, Vector3d Step, [property: Range(1, int.MaxValue)] int Count) : FrameArray;

    public sealed record Grid(Plane Start, Seq<(Vector3d Step, int Count)> Axes) : FrameArray;

    public sealed record Polar(Plane Start, Line Axis, [property: Range(1, int.MaxValue)] int Count, double Sweep) : FrameArray;

    public sealed record Along(Rail Rail, Spacing Spacing) : FrameArray;

    public sealed record OnSurface(Surface Surface, Seq<Point2d> At) : FrameArray;

    // --- [STATIONS]

    public Fin<Seq<Station>> Stations(Tolerances tolerances)
        => Fault.Unless(Validator.TryValidateObject(this, new(this), validationResults: null, validateAllProperties: true), RhinoReason.OutOfRange, this).Bind(_ => this switch {
            Through { At: var at } => Indexed(at),
            Linear { Start: var start, Step: var step, Count: var count } => Indexed(toSeq(Range(0, count)).Map(at => start with { Origin = start.Origin + step * at }).Strict()),
            Grid { Start: var start, Axes: var axes } => Fault.Unless(axes.ForAll(static axis => axis.Count > 0), RhinoReason.OutOfRange, axes.Map(static axis => axis.Count))
                .Map(_ => Indexed(axes.Fold(Seq(Vector3d.Zero), static (offsets, axis) => toSeq(Range(0, axis.Count)).Bind(at => offsets.Map(offset => offset + axis.Step * at)))
                    .Map(offset => start with { Origin = start.Origin + offset }).Strict())),
            Polar { Start: var start, Axis: var axis, Count: var count, Sweep: var sweep } =>
                from finite in Fault.Unless(double.IsFinite(sweep), RhinoReason.OutOfRange, sweep)
                let turn = (double.Abs(sweep) >= double.Tau - RhinoMath.ZeroTolerance, count) switch {
                    (true, _) => sweep / count,
                    (false, > 1) => sweep / (count - 1),
                    (false, _) => 0d,
                }
                from planes in Products.Each(toSeq(Range(0, count)).Map(at => Transform.Rotation(turn * at, axis.Direction, axis.From)), (rotation, index) =>
                    Conversions.Present(new Plane(rotation * start.Origin, rotation * start.XAxis, rotation * start.YAxis)).ToFin(Fault.Of(RhinoReason.Declined, rotation, index)))
                select Indexed(planes),
            Along { Rail: var rail, Spacing: var spacing } =>
                from at in spacing.Normalized(tolerances, rail.Path)
                from frames in rail.Alignment.Frames(rail.Path, at.Map(static row => row.Parameter))
                select at.Zip(frames, static (row, frame) => new Station(row.Parameter, row.Normalized, frame)).Strict(),
            OnSurface { Surface: var surface, At: var at } => Products.Each(at, (uv, index) =>
                Fault.Unless(surface.FrameAt(uv.X, uv.Y, out Plane frame), RhinoReason.Declined, uv, index).Map(_ => frame)).Map(Indexed),
        });

    public Fin<Seq<(Station Station, Transform Xform)>> Placements(Tolerances tolerances, Plane basis, LawPlacement placement)
        => Stations(tolerances).Map(stations => stations.Map(station => (Station: station, Xform: placement.At(basis, station.Frame, station.Normalized))).Strict());

    private static Seq<Station> Indexed(Seq<Plane> planes)
        => planes.Map((plane, index) => new Station(index, planes.Count switch {
            > 1 => index / (planes.Count - 1d),
            _ => 0d,
        }, plane)).Strict();
}

public sealed record Arrayed(FrameArray Frames, Plane Basis) : IOperation<GeometryBase, Shapes<GeometryBase>> {
    public LawPlacement Placement { get; init; } = new();

    public IO<Shapes<GeometryBase>> Run(Conditions conditions, GeometryBase subject)
        => Products.OnGeometry([subject], IO.lift(() => Frames.Placements(conditions.Tolerances, Basis, Placement))
            .Bind(placed => Products.Transfer(placed.Map(row => EditStage.Geometry<GeometryBase>().Apply(subject, [Step.Transformed<GeometryBase>(row.Xform)]))))
            .Map(static copies => new Shapes<GeometryBase>(copies)));
}
