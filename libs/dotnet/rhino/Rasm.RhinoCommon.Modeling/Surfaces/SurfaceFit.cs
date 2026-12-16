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

    [MethodShape]
    public static Fin<PointGrid> Validated(Seq<Point3d> points, int uCount) => TryCreate(points, uCount, out PointGrid? grid, out Fault<RhinoReason>? fault) ? grid : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref Seq<Point3d> points, ref int uCount)
        => validationError = (uCount, points.Count) switch {
            ( >= 2, var count) when count / uCount >= 2 && count % uCount is 0 => null,
            var (rows, count) => Fault.Of(RhinoReason.OutOfRange, (Points: count, UCount: rows)),
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SurfaceFit : IOperation<PointGrid, Shapes<Surface>> {

    // --- [CASES]

    public sealed record Through : SurfaceFit {
        [Range(1, 11)] public int UDegree { get; init; } = 3;
        [Range(1, 11)] public int VDegree { get; init; } = 3;
        public bool UClosed { get; init; }
        public bool VClosed { get; init; }
    }

    public sealed record Controlled : SurfaceFit {
        [Range(1, 11)] public int UDegree { get; init; } = 3;
        [Range(1, 11)] public int VDegree { get; init; } = 3;
    }

    public sealed record Corners : SurfaceFit;

    // --- [RUN]

    public IO<Shapes<Surface>> Run(Conditions conditions, PointGrid points)
        => (this switch {
            Through { UDegree: var uDegree, VDegree: var vDegree, UClosed: var uClosed, VClosed: var vClosed } => Products.Of<Surface>(() =>
                NurbsSurface.CreateThroughPoints(points.Points, points.UCount, points.VCount, uDegree, vDegree, uClosed, vClosed)),
            Controlled { UDegree: var uDegree, VDegree: var vDegree } => Products.Of<Surface>(() =>
                NurbsSurface.CreateFromPoints(points.Points, points.UCount, points.VCount, uDegree, vDegree)),
            Corners => points.Points switch {
                [var first, var second, var third, var fourth] when points.UCount is 2 => Products.Of<Surface>(() =>
                    NurbsSurface.CreateFromCorners(first, third, fourth, second, conditions.Tolerances.Absolute)),
                var other => IO.fail<Surface>(Fault.Of(RhinoReason.Mismatched, (points.UCount, points.VCount, Points: other.Count))),
            },
        }).Map(static surface => new Shapes<Surface>(surface));
}
