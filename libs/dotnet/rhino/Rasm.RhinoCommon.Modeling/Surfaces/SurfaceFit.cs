using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class PointGrid {
    public Seq<Point3d> Points { get; }

    public int UCount { get; }

    public int VCount => Points.Count / UCount;

    public static Fin<PointGrid> Validated(Seq<Point3d> points, int uCount) => TryCreate(points, uCount, out PointGrid? grid, out Fault<RhinoReason>? fault) ? grid : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref Seq<Point3d> points, ref int uCount)
        => validationError = (uCount, points.Count) switch {
            ( >= 2, var count) when count / uCount >= 2 && count % uCount is 0 => null,
            var (rows, count) => Fault.Of(RhinoReason.OutOfRange, (Points: count, UCount: rows)),
        };
}

[ComplexValueObject]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class HermiteGrid {
    public Seq<double> U { get; }

    public Seq<double> V { get; }

    public Seq<(Point3d Point, Vector3d UTangent, Vector3d VTangent, Vector3d Twist)> Stations { get; }

    public static Fin<HermiteGrid> Validated(Seq<double> u, Seq<double> v, Seq<(Point3d, Vector3d, Vector3d, Vector3d)> stations)
        => TryCreate(u, v, stations, out HermiteGrid? grid, out Fault<RhinoReason>? fault) ? grid : fault;

    static partial void ValidateFactoryArguments(
        ref Fault<RhinoReason>? validationError, ref Seq<double> u, ref Seq<double> v, ref Seq<(Point3d Point, Vector3d UTangent, Vector3d VTangent, Vector3d Twist)> stations)
        => validationError = (Rising(u), Rising(v), stations.Count == (long)u.Count * v.Count) switch {
            (true, true, true) => null,
            _ => Fault.Of(RhinoReason.OutOfRange, (U: u.Count, V: v.Count, Stations: stations.Count)),
        };

    private static bool Rising(Seq<double> values) => values.Count >= 2 && values.ForAll(double.IsFinite) && values.Zip(values.Tail).ForAll(static pair => pair.First < pair.Second);
}

public closed record SurfaceFit : IOperation<PointGrid, Shapes<Surface>> {
    public abstract IO<Shapes<Surface>> Run(Conditions conditions, PointGrid points);

    public sealed record Through : SurfaceFit {
        [Range(1, 11)] public int UDegree { get; init; } = 3;
        [Range(1, 11)] public int VDegree { get; init; } = 3;
        public bool UClosed { get; init; }
        public bool VClosed { get; init; }

        public override IO<Shapes<Surface>> Run(Conditions conditions, PointGrid points)
            => Products.Of<Surface>(() => NurbsSurface.CreateThroughPoints(points.Points, points.UCount, points.VCount, UDegree, VDegree, UClosed, VClosed))
                .Map(static surface => new Shapes<Surface>(surface));
    }

    public sealed record Controlled : SurfaceFit {
        [Range(1, 11)] public int UDegree { get; init; } = 3;
        [Range(1, 11)] public int VDegree { get; init; } = 3;

        public override IO<Shapes<Surface>> Run(Conditions conditions, PointGrid points)
            => Products.Of<Surface>(() => NurbsSurface.CreateFromPoints(points.Points, points.UCount, points.VCount, UDegree, VDegree)).Map(static surface => new Shapes<Surface>(surface));
    }

    public sealed record Corners : SurfaceFit {
        public override IO<Shapes<Surface>> Run(Conditions conditions, PointGrid points)
            => points.Points switch {
                [var first, var second, var third, var fourth] when points.UCount is 2 => Products.Of<Surface>(() =>
                        NurbsSurface.CreateFromCorners(first, third, fourth, second, conditions.Tolerances.Absolute))
                    .Map(static surface => new Shapes<Surface>(surface)),
                var other => IO.fail<Shapes<Surface>>(Fault.Of(RhinoReason.Mismatched, (UCount: points.UCount, VCount: points.VCount, Points: other.Count))),
            };
    }
}
