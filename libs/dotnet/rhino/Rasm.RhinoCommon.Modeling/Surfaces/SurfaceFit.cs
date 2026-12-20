using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class PointGrid {
    public Seq<Point3d> Points { get; }

    public int UCount { get; }

    public int VCount => Points.Count / UCount;

    [MethodShape]
    public static Fin<PointGrid> Validated(Seq<Point3d> points, int uCount) => TryCreate(points, uCount, out PointGrid? grid, out Fault<RhinoReason>? fault) ? grid : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref Seq<Point3d> points, ref int uCount)
        => validationError = (uCount, points.Count) switch {
            ( >= 2, var count) when count / uCount >= 2 && count % uCount is 0 => null,
            var (rows, count) => Fault.Of(RhinoReason.OutOfRange, (Points: count, UCount: rows)),
        };
}

public closed record SurfaceFit : IOperation<PointGrid, Shapes<Surface>> {
    // --- [CASES]

    public closed record Spline : SurfaceFit {
        [Range(1, KnotChange.MaximumDegree)] public int UDegree { get; init; } = 3;
        [Range(1, KnotChange.MaximumDegree)] public int VDegree { get; init; } = 3;
    }

    public sealed record Through : Spline {
        public bool UClosed { get; init; }
        public bool VClosed { get; init; }
    }

    public sealed record Controlled : Spline;

    public sealed record Corners : SurfaceFit;

    // --- [RUN]

    public IO<Shapes<Surface>> Run(Conditions conditions, PointGrid points)
        => (this switch {
            Spline spline => IO.lift(Degrees(spline.UDegree, spline.VDegree, points.UCount, points.VCount))
                .Bind(_ => Calls.Of<Surface>(() => spline switch {
                    Through through => NurbsSurface.CreateThroughPoints(
                        points.Points, points.UCount, points.VCount, through.UDegree, through.VDegree, through.UClosed, through.VClosed),
                    Controlled control => NurbsSurface.CreateFromPoints(points.Points, points.UCount, points.VCount, control.UDegree, control.VDegree),
                })),
            Corners => points.Points switch {
                [var first, var second, var third, var fourth] => Calls.Of<Surface>(() =>
                    NurbsSurface.CreateFromCorners(first, third, fourth, second, conditions.Tolerances.Absolute)),
                _ => IO.fail<Surface>(Fault.Of(RhinoReason.Mismatched, (points.UCount, points.VCount))),
            },
        }).Map(static surface => new Shapes<Surface>(surface));

    internal static Fin<Unit> Degrees(int u, int v, int uPoints, int vPoints, int limit = int.MaxValue)
        => Fault.Unless(KnotChange.Fits(u, uPoints, limit) && KnotChange.Fits(v, vPoints, limit), RhinoReason.OutOfRange, (u, v, uPoints, vPoints));
}
