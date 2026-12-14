using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SurfaceJet(Point3d Point, Vector3d Normal, Seq<Seq<Vector3d>> Orders) {
    public Option<Vector3d> Partial(int du, int dv)
        => du >= 0 && dv >= 0 && du <= Orders.Count - dv && du + dv is > 0 and var order ? Orders[order - 1].At(dv) : None;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record CurvatureSource {
    public sealed record OnSurface(Surface Surface, Seq<Point2d> At) : CurvatureSource;

    public sealed record OnSubD(SubD SubD, Seq<SubDComponentParameter> At, SubD.ExtraordinaryVertexCurvature Extraordinary) : CurvatureSource;

    public sealed record OnMesh(Mesh Mesh) : CurvatureSource;

    public IO<Seq<Option<SurfaceCurvature>>> Sample(Tolerances tolerances)
        => Switch(
            tolerances,
            onSurface: static (at, of) =>
                (of.Surface is BrepFace ? IO.pure(of.At) : IO.lift(() => SurfaceEvaluation.InDomain(of.Surface, of.At)))
                    .Bind(points => Sampled(() => points.Map(uv => Regular(of.Surface, uv, at.Absolute)))),
            onSubD: static (_, of) => Sampled(() => of.At.Map(parameter => of.SubD.EvaluateCurvature(parameter, of.Extraordinary, out SurfaceCurvature curvature) ? curvature : null)),
            onMesh: static (_, of) => iff(
                IO.lift(() => of.Mesh.HasPrincipalCurvatures),
                Sampled(() => toSeq(of.Mesh.PrincipalCurvatures)),
                (Approximated(of.Mesh, CurvatureStyle.GaussianCurvature), Approximated(of.Mesh, CurvatureStyle.MeanCurvature))
                    .Apply(static (gaussian, mean) => toSeq(gaussian.Zip(mean, static (k, h) =>
                        Optional(double.IsNaN(k) || double.IsNaN(h) ? null : SurfaceCurvature.CreateFromGaussianAndMeanCurvatures(k, -h)))).Strict()).As()).As());

    private static IO<double[]> Approximated(Mesh mesh, CurvatureStyle style)
        => IO.lift(() => Fault.Unless(mesh.ComputeCurvatureApproximation((int)style, out double[] values), RhinoReason.Declined, style).Map(_ => values));

    private static IO<Seq<Option<SurfaceCurvature>>> Sampled(Func<Seq<SurfaceCurvature?>> samples)
        => IO.lift(() => samples().Map(static sample => Optional(sample)).Strict());

    private static SurfaceCurvature? Regular(Surface surface, Point2d uv, double tolerance)
        => (surface is BrepFace face && face.IsPointOnFace(uv.X, uv.Y, tolerance) is PointFaceRelation.Exterior) || surface.IsAtSingularity(uv.X, uv.Y, exact: false)
            ? null
            : surface.CurvatureAt(uv.X, uv.Y);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SurfaceEvaluation {

    // --- [SAMPLING]

    public static IO<SurfaceJet> Jet(Surface surface, Point2d uv, int order)
        => IO.lift(() =>
            from held in InDomain(surface, Seq(uv))
            let normal = surface.NormalAt(uv.X, uv.Y)
            from jet in (
                Fault.Unless(surface.Evaluate(uv.X, uv.Y, order, out Point3d point, out Vector3d[] partials), RhinoReason.Declined, uv),
                Fault.Unless(normal != Vector3d.Zero, RhinoReason.Invalid, normal))
                .Apply((_, _) => new SurfaceJet(point, normal, toSeq(Enumerable.Range(1, order).Select(k => toSeq(partials.AsSpan((k * (k + 1) / 2) - 1, k + 1).ToArray()))).Strict())).As()
            select jet);

    // --- [CURVES]

    public static IO<Seq<Curve>> IsoCurves(Surface surface, SurfaceDirection constant, double parameter)
        => IO.lift(() => Conversions.Within(constant.Domain(surface), parameter))
            .Bind(t => surface is BrepFace face
                ? Products.Many(() => face.TrimAwareIsoCurve(constant.Across.Index, t), required: false)
                : Products.Of(() => surface.IsoCurve(constant.Across.Index, t)).Map(static curve => Seq(curve)));

    // --- [SCANS]

    public static Seq<double> Discontinuities(Tolerances tolerances, Surface surface, SurfaceDirection direction, Continuity kind)
        => CurveEvaluation.Breaks(tolerances, kind, surface.IsClosed(direction.Index), direction.Domain(surface),
            (read, t0, t1, cosAngleTolerance, curvatureTolerance) =>
                Conversions.Present(surface.GetNextDiscontinuity(direction.Index, read, t0, t1, cosAngleTolerance, curvatureTolerance, out double t), t));

    // --- [DOMAIN]

    internal static Fin<Seq<Point2d>> InDomain(Surface surface, Seq<Point2d> at) {
        (Interval u, Interval v) = (SurfaceDirection.U.Domain(surface), SurfaceDirection.V.Domain(surface));
        return at.Traverse(uv => (Conversions.Within(u, uv.X), Conversions.Within(v, uv.Y)).Apply((_, _) => uv).As()).As();
    }
}
