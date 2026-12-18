using System.ComponentModel.DataAnnotations;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public closed record CurvatureSubject {
    public sealed record OnSurface(Surface Surface, Seq<Point2d> At) : CurvatureSubject;
    public sealed record OnSubD(SubD SubD, Seq<SubDComponentParameter> At) : CurvatureSubject {
        public SubD.ExtraordinaryVertexCurvature Extraordinary { get; init; }
    }
    public sealed record OnMesh(Mesh Mesh) : CurvatureSubject {
        public bool Laplacian { get; init; }
    }

    // --- [QUERIES]

    public static IO<MeshCurvatureStats> Statistics(CurvatureStyle style, params Seq<Mesh> meshes)
        => Calls.OnGeometry(meshes.Map(static GeometryBase (mesh) => mesh),
            from known in IO.lift(Conversions.Known(style))
            from present in IO.lift(() => Fault.Unless(meshes.Exists(static mesh => mesh.HasPrincipalCurvatures), RhinoReason.Missing, nameof(Mesh.PrincipalCurvatures)))
            from stats in Calls.Of(() => MeshCurvatureStats.CreateFromMeshes(meshes, known))
            select stats);

    public IO<Seq<Option<SurfaceCurvature>>> Run(Conditions conditions)
        => this switch {
            OnSurface of => Calls.OnGeometry([of.Surface], IO.lift(() => of.At.Traverse(of.Surface.Within).As().Map(points => points
                .Map(uv => of.Surface.IsAtSingularity(uv.X, uv.Y, exact: false)
                    || (of.Surface is BrepFace face && face.IsPointOnFace(uv.X, uv.Y, conditions.Tolerances.Absolute) is PointFaceRelation.Exterior)
                    ? None
                    : Checked(of.Surface.CurvatureAt(uv.X, uv.Y), of.Surface is BrepFace { OrientationIsReversed: true }))
                .Strict()))),
            OnSubD of => Calls.OnGeometry([of.SubD], IO.lift(() => of.At.Map(parameter => Checked(SurfaceCurvature.CreateFromSubD(of.SubD, parameter, of.Extraordinary))).Strict())),
            OnMesh of => Calls.OnGeometry([of.Mesh], IO.lift(() => of.Mesh.HasPrincipalCurvatures
                ? Principal(of.Mesh, negate: false)
                : Native.Available ? Computed(of.Mesh, of.Laplacian) : Approximated(of.Mesh))),
        };

    private static Option<SurfaceCurvature> Checked(SurfaceCurvature? curvature, bool reverse = false) {
        return curvature switch {
            null => None,
            { IsSet: true } when reverse => Reversed(curvature),
            { IsSet: true } => Some(curvature),
            _ => fun(curvature.Dispose)().Return(Option<SurfaceCurvature>.None),
        };

        static Option<SurfaceCurvature> Reversed(SurfaceCurvature source) {
            using SurfaceCurvature held = source;
            double strongest = -held.Kappa(0);
            double weakest = -held.Kappa(1);
            Vector3d across = held.Direction(0);
            SurfaceCurvature? owned = null;
            try {
                owned = held.UVPoint.IsValid && Plane.CreateFromFrame(held.Point, across, Vector3d.CrossProduct(across, held.Normal)) is { IsValid: true } frame
                    ? SurfaceCurvature.Create(strongest, weakest, held.UVPoint, frame)
                    : SurfaceCurvature.CreateFromPrincipalCurvatures(strongest, weakest);
                Option<SurfaceCurvature> result = Optional(owned).Filter(static value => value.IsSet);
                owned = result.IsSome ? null : owned;
                return result;
            } finally {
                owned?.Dispose();
            }
        }
    }

    private static Seq<Option<SurfaceCurvature>> Principal(Mesh mesh, bool negate)
        => toSeq(mesh.PrincipalCurvatures).Map(curvature => Checked(curvature, negate)).Strict();

    private static Fin<Seq<Option<SurfaceCurvature>>> Approximated(Mesh mesh) {
        Fin<Seq<double>> Values(CurvatureStyle style) => mesh.ComputeCurvatureApproximation((int)style, out double[] values) ? toSeq(values) : Fault.Of(RhinoReason.Declined, style);

        return from gaussian in Values(CurvatureStyle.GaussianCurvature)
               from mean in Values(CurvatureStyle.MeanCurvature)
               from complete in Fault.Unless(gaussian.Count == mesh.Vertices.Count && mean.Count == gaussian.Count, RhinoReason.Mismatched, (gaussian.Count, mean.Count))
               select gaussian.Zip(mean, static (k, h) =>
                   from product in Conversions.Present(k).Filter(RhinoMath.IsValidDouble)
                   from average in Conversions.Present(h).Filter(RhinoMath.IsValidDouble)
                   from curvature in Checked(SurfaceCurvature.CreateFromGaussianAndMeanCurvatures(product, -average))
                   select curvature).Strict();
    }

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Seq<Option<SurfaceCurvature>>> Computed(Mesh mesh, bool laplacian)
        => Native.Geometry<Mesh>((mesh.ObjectType, laplacian), made => {
            rhino_mesh_edit edit = new() { kind = rhino_mesh_edit_kind.compute_curvature, data = new() { uses_laplacian = laplacian } };
            return ModelingNative.rhino_mesh_edit_apply((void*)Interop.NativeGeometryConstPointer(mesh), &edit, (void**)made);
        }, mesh).Map(static copy => {
            using Mesh computed = copy;
            return Principal(computed, negate: true);
        });
}

public sealed record WallThickness([property: Range(double.Epsilon, double.MaxValue)] double Maximum) {
    public Option<double> SharpAngle { get; init; }

    public IO<Seq<MeshThicknessMeasurement>> Run(Seq<Mesh> meshes)
        => from limits in IO.lift((
               Fault.Unless(Maximum is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, Maximum),
               SharpAngle.Traverse(static angle => Fault.Unless(angle is > 0d and <= double.Pi, RhinoReason.OutOfRange, angle)).As()).Apply(static (_, _) => unit).As())
           from token in cancelToken
           from measured in Calls.OnGeometry(meshes.Map(static GeometryBase (mesh) => mesh), IO.lift(() => Conversions.Rows(SharpAngle.Match(
               Some: angle => Mesh.ComputeThickness(meshes, Maximum, angle, token),
               None: () => Mesh.ComputeThickness(meshes, Maximum, token)))))
           from completed in IO.lift(token.IsCancellationRequested ? Fin.Fail<Unit>(Errors.Cancelled) : unit)
           select measured;
}
