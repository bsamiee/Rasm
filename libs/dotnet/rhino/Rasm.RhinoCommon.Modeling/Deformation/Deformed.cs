using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Deformed(Morph Morph) : GeometryEdit {
    [Description("Whether a piece bends with the space or keeps its shape and is only placed")]
    public PieceFit Pieces { get; init; }

    internal override bool SelfContained => false;

    public override IO<Shapes<T>> Run<T>(Conditions conditions, Seq<T> subjects) => Morph.With(conditions, prepared => prepared.Copies(subjects, Pieces));

    internal override IO<GeometryBase> Changed(Conditions conditions, GeometryBase subject) => Morph.With(conditions, prepared => prepared.Stepped<GeometryBase>(Pieces).Run(subject));

    internal override IO<Seq<Step<GeometryBase>>> Prepared(Conditions conditions) => Morph.Prepare(conditions).Map(prepared => Seq(prepared.Stepped<GeometryBase>(Pieces)));
}

public sealed record Transformed(Transform By) : GeometryEdit {
    internal override IO<GeometryBase> Changed(Conditions conditions, GeometryBase subject) => Step.Transformed<GeometryBase>(By).Run(subject);

    public static IO<Shapes<T>> Copies<T>(Seq<T> subjects, params Seq<Transform> transforms) where T : GeometryBase
        => Operations.Copies(subjects, transforms.Map(static transform => Seq(Step.Transformed<T>(transform))));

    public static Fin<(Transformed Edit, Conditions Conditions)> BetweenUnits(Conditions conditions, LengthUnit source, LengthUnit target)
        => from known in Fault.Unless(!LengthUnit.IsUnset(in source) && !LengthUnit.IsUnset(in target), RhinoReason.Invalid, (source, target))
           from compatible in Fault.Unless(LengthUnit.IsNone(in source) == LengthUnit.IsNone(in target), RhinoReason.Mismatched, (source, target))
           let factor = LengthUnit.Scale(in source, in target)
           from scaled in conditions.Tolerances.Scaled(factor)
           select (new Transformed(new Transform(factor)), conditions with { Tolerances = scaled });
}

[Description("Smooths a curve, a surface or a mesh, of which the vertices named")]
public sealed record Smoothed(double Factor) : GeometryEdit {
    public (bool X, bool Y, bool Z) Axes { get; init; } = (true, true, true);

    public bool FixBoundaries { get; init; } = true;

    public SmoothingCoordinateSystem CoordinateSystem { get; init; }

    public Plane Plane { get; init; } = Plane.WorldXY;

    [Range(1, int.MaxValue)] public int Iterations { get; init; } = 1;

    public Seq<int> Vertices { get; init; }

    internal override Option<Step<Curve>> OnCurve(Conditions conditions)
        => Passed<Curve>(curve => curve.Smooth(Factor, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane));

    internal override Option<Step<Surface>> OnSurface(Conditions conditions)
        => Passed<Surface>(surface => surface.Smooth(Factor, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane));

    internal override Option<Step<Mesh>> OnMesh(Conditions conditions)
        => Step.Write<Mesh>(mesh => IO.lift(() => Valid.Bind(_ => mesh.Within(ComponentIndexType.MeshVertex, Vertices))).Bind(held => Calls.Accepted(() => held.IsEmpty
            ? mesh.Smooth(Factor, Iterations, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane)
            : mesh.Smooth(held, Factor, Iterations, Axes.X, Axes.Y, Axes.Z, FixBoundaries, CoordinateSystem, Plane))));

    private Option<Step<T>> Passed<T>(Func<T, T?> smooth) where T : GeometryBase
        => Vertices.IsEmpty ? Step.Then<T>(staged => IO.lift(Valid).Bind(_ => EditStage.InPlace<T>()
            .Apply(staged, toSeq(Range(0, Iterations)).Map(_ => Step.Then<T>(held => Calls.Of(() => smooth(held)))).Strict()))) : None;

    private Fin<Unit> Valid
        => from system in Conversions.Known(CoordinateSystem)
           from ranged in Fault.Unless(RhinoMath.IsValidDouble(Factor) && Iterations > 0, RhinoReason.OutOfRange, (Factor, Iterations))
           from frame in Fault.Unless(system is not SmoothingCoordinateSystem.CPlane || Plane.IsValid, RhinoReason.Invalid, Plane)
           select unit;
}

public readonly union ControlChange(Point3d, Vector3d, Transform, double, ControlPoint, (double U, double V, double N)) {
    public Fin<ControlPoint> Applied(ControlPoint source, Option<(Vector3d U, Vector3d V, Vector3d N)> directions = default) {
        Fin<ControlPoint> changed = this switch {
            Point3d to => source with { Location = to },
            Vector3d by => source with { Location = source.Location + by },
            Transform by => source with { Location = by * source.Location },
            double weight when weight is not 0d && RhinoMath.IsValidDouble(weight) => new ControlPoint(source.Location, weight),
            double weight => Fault.Of(RhinoReason.OutOfRange, weight),
            ControlPoint value => value,
            ValueTuple<double, double, double>(var u, var v, var n) => directions.ToFin(Fault.Of(RhinoReason.Unavailable, source))
                .Map(frame => source with { Location = source.Location + u * frame.U + v * frame.V + n * frame.N }),
            null => Fault.Of(RhinoReason.Missing, source),
        };
        return changed.Bind(point => Fault.Ensure(point, Valid, RhinoReason.Invalid));
    }

    internal static bool Valid(ControlPoint point) => point.Location.IsValid && point.Weight is not 0d && RhinoMath.IsValidDouble(point.Weight);

    internal static Fin<Seq<(T At, ControlPoint Point)>> Prepared<T>(
        Seq<(T At, ControlChange Change)> changes, Func<T, Fin<ControlPoint>> read, Func<T, Option<(Vector3d U, Vector3d V, Vector3d N)>>? directions = null) where T : notnull
        => Conversions.Unique(changes, static row => row.At).Bind(distinct => Calls.Each(distinct, (row, index) => read(row.At)
            .Bind(point => row.Change.Applied(point, directions is not null && row.Change is ValueTuple<double, double, double> ? directions(row.At) : None)
                .Map(moved => Conversions.Present(!point.Equals(moved), (row.At, moved))))
            .MapFail(error => error.Indexed(index))))
            .Map(static rows => rows.Somes().Strict());

    internal static IO<uint> Moved<T>(Seq<(T At, ControlChange Change)> changes, Func<T, Fin<Point3d>> read, Func<T, Point3d, Fin<Unit>> write) where T : notnull
        => IO.lift(() =>
            from rows in Prepared(changes, at => read(at).Map(static point => new ControlPoint(point)))
            from unweighted in Fault.Unless(rows.ForAll(static row => row.Point.Weight is 1d), RhinoReason.Unsupported, changes)
            from written in rows.FoldM(unit, (_, row) => write(row.At, row.Point.Location)).As()
            select (uint)rows.Count);

    internal static IO<Unit> Edited<T>(
        Seq<(T At, ControlChange Change)> changes, Func<T, Fin<ControlPoint>> read, Func<T, Option<(Vector3d U, Vector3d V, Vector3d N)>> directions,
        Func<bool> rational, Func<T, ControlPoint, bool> write) where T : notnull
        => IO.lift(() =>
            from rows in Prepared(changes, read, directions)
            from weighted in Fault.Unless(rows.ForAll(static row => row.Point.Weight is 1d) || rational(), RhinoReason.Declined, changes)
            from written in rows.FoldM(unit, (_, row) => Fault.Unless(write(row.At, row.Point), RhinoReason.Declined, row.At)).As()
            select written);
}

public sealed record AlignedShapes(params Seq<GeometryBase> Values) : Shapes<GeometryBase>(Values) {
    public int Moved { get; init; }
}

public sealed record VertexAlignment : IOperation<Seq<GeometryBase>, AlignedShapes> {
    public Option<double> Distance { get; init; }

    public bool OnlyNaked { get; init; }

    public bool Average { get; init; }

    public Seq<Seq<bool>> Vertices { get; init; }

    public static Option<double> Suggested(Seq<GeometryBase> subjects)
        => VertexAligner.SuggestDistance(subjects) switch {
            > 0d and < double.PositiveInfinity and var distance => Some(distance),
            _ => None,
        };

    public IO<AlignedShapes> Run(Conditions conditions, Seq<GeometryBase> subjects)
        => Calls.OnGeometry(subjects,
            (from distance in IO.lift(Fault.Unless(Distance.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, Distance))
             from count in IO.lift(Fault.Unless(Vertices.IsEmpty || Vertices.Count == subjects.Count, RhinoReason.Mismatched, (Vertices.Count, subjects.Count)))
             from accepted in IO.lift(() => Calls.Each(subjects, Validated))
             from copies in Scopes.Acquired(Scopes.Transfer(subjects.Map(static subject => Calls.Copied(subject))))
             from moved in IO.lift(() => (Distance || Suggested(copies)).Match(
                 Some: limit => VertexAligner.Align(copies, limit, OnlyNaked, Average, Vertices.IsEmpty ? null : Vertices.Map(static row => row.AsEnumerable())),
                 None: static () => 0))
             from aligned in IO.lift(Fault.Unless(moved >= 0, RhinoReason.Declined, moved))
             select new AlignedShapes(copies) { Moved = moved, Sources = copies.Map(static (_, index) => Seq(index)).Strict() }).BracketFail());

    private Fin<Unit> Validated(GeometryBase subject, int index)
        => Fault.Unless(VertexAligner.SupportsGeometry(subject), RhinoReason.Mismatched, subject.ObjectType, index)
            .Bind(_ => (Vertices.IsEmpty, subject) switch {
                (true, _) => unit,
                (_, SubD subd) => Sized(subd.Vertices.Count, index)
                    .Bind(_ => Fault.Unless(Vertices[index].ForAll(static chosen => chosen), RhinoReason.Unsupported, subd.ObjectType, index)),
                (_, Mesh mesh) => Sized(mesh.Vertices.Count, index),
                (_, PointCloud cloud) => Sized(cloud.Count, index),
                (_, Point) => Sized(1, index),
                (_, NurbsCurve curve) => Sized(curve.Points.Count, index),
                (_, Curve curve) when curve.TryGetPolyline(out Polyline line) => Sized(line.Count, index),
                _ => Fault.Of(RhinoReason.Unsupported, subject.ObjectType, index),
            });

    private Fin<Unit> Sized(int count, int index) => Fault.Unless(Vertices[index].Count == count, RhinoReason.Mismatched, (Vertices[index].Count, count), index);
}
