using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Placement;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Station(double Parameter, double Normalized, Plane Frame);

public closed record FrameArray {
    public sealed record Through(Seq<Plane> At) : FrameArray;

    public sealed record Linear(Plane Start, Vector3d Step, [property: Range(1, int.MaxValue)] int Count) : FrameArray;

    public sealed record Grid(Plane Start, Seq<(Vector3d Step, int Count)> Axes) : FrameArray;

    public sealed record Polar(Plane Start, Line Axis, [property: Range(1, int.MaxValue)] int Count, double Sweep) : FrameArray;

    public sealed record Along(Rail Rail, Spacing Spacing) : FrameArray;

    public sealed record OnSurface(Surface Surface, Seq<Point2d> At) : FrameArray;

    // --- [STATIONS]

    public Fin<Seq<Station>> Stations(Tolerances tolerances)
        => this switch {
            Through through => Indexed(through.At),
            Linear linear => new Grid(linear.Start, [(linear.Step, linear.Count)]).Stations(tolerances),
            Grid grid =>
                from axes in Calls.Each(grid.Axes, static (axis, index) =>
                    Fault.Unless(axis.Count > 0, RhinoReason.OutOfRange, axis.Count, index)
                        .Bind(_ => Fault.Unless(axis.Step.IsValid, RhinoReason.Invalid, axis.Step, index)).Map(_ => axis))
                let offsets = axes.Fold(Seq(Vector3d.Zero), static (prior, axis) =>
                    toSeq(Range(0, axis.Count)).Bind(at => prior.Map(offset => offset + axis.Step * at)))
                from stations in Indexed(offsets.Map(offset => grid.Start with { Origin = grid.Start.Origin + offset }).Strict())
                select stations,
            Polar polar =>
                from validSweep in Fault.Unless(polar.Count > 0 && RhinoMath.IsValidDouble(polar.Sweep), RhinoReason.OutOfRange, polar)
                from valid in Fault.Unless(polar.Axis.IsValid && polar.Start.IsValid, RhinoReason.Invalid, polar)
                let divisions = double.Abs(polar.Sweep) >= double.Tau - RhinoMath.ZeroTolerance ? polar.Count : polar.Count - 1
                let turn = divisions > 0 ? polar.Sweep / divisions : 0d
                from stations in Indexed(toSeq(Range(0, polar.Count)).Map(index => {
                    Plane frame = polar.Start;
                    return frame.Rotate(turn * index, polar.Axis.UnitTangent, polar.Axis.From) ? frame : Plane.Unset;
                }).Strict())
                select stations,
            Along { Rail: var rail, Spacing: var spacing } =>
                from at in spacing.Normalized(tolerances, rail.Path)
                from frames in rail.Alignment.Frames(rail.Path, at.Map(static row => row.Parameter))
                from stations in Calls.Each(frames, (frame, index) => Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame, index)
                    .Map(_ => new Station(at[index].Parameter, at[index].Normalized, frame)))
                select stations,
            OnSurface { Surface: var surface, At: var at } => Calls.Each(at, (uv, index) =>
                Fault.Unless(surface.FrameAt(uv.X, uv.Y, out Plane frame), RhinoReason.Declined, uv, index).Map(_ => frame)).Bind(Indexed),
        };

    public Fin<Seq<(Station Station, Transform Xform)>> Placements(Tolerances tolerances, Plane basis, LawPlacement placement)
        => Stations(tolerances).Bind(stations => Calls.Each(stations, (station, index) => {
            Transform xform = placement.At(basis, station.Frame, station.Normalized);
            return Fault.Unless(xform.IsValid, RhinoReason.Invalid, xform, index).Map(_ => (station, xform));
        }));

    private static Fin<Seq<Station>> Indexed(Seq<Plane> planes)
        => Calls.Each(planes, (plane, index) => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane, index)
            .Map(_ => new Station(index, planes.Count > 1 ? index / (planes.Count - 1d) : 0d, plane)));
}

public sealed record Arrayed(FrameArray Frames, Plane Basis) : IOperation<GeometryBase, Shapes<GeometryBase>> {
    public LawPlacement Placement { get; init; } = new();

    public IO<Shapes<GeometryBase>> Run(Conditions conditions, GeometryBase subject) => Run(conditions, Seq(subject));

    public IO<Shapes<T>> Run<T>(Conditions conditions, Seq<T> subjects) where T : GeometryBase
        => Calls.OnGeometry(subjects.Map(static GeometryBase (subject) => subject) + Frames switch {
            FrameArray.Along along => along.Rail.Guides,
            FrameArray.OnSurface grid => Seq<GeometryBase>(grid.Surface),
            FrameArray.Through or FrameArray.Linear or FrameArray.Grid or FrameArray.Polar => Seq<GeometryBase>(),
        },
            from placements in IO.lift(() => Frames.Placements(conditions.Tolerances, Basis, Placement))
            let stage = EditStage.Geometry<T>()
            from copies in Scopes.Transfer(placements.Bind(placed => subjects.Map(subject => stage.Apply(subject, [Step.Transformed<T>(placed.Xform)])
                .Bind(edited => ReferenceEquals(edited, subject) ? Calls.Copied(subject) : IO.pure(edited)))))
            select new Shapes<T>(copies) { Sources = copies.Map((_, index) => Seq(index % subjects.Count)).Strict() });
}
