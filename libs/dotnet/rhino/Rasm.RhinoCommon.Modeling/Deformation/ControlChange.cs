using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [MODELS] --------------------------------------------------------------------------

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
