using System.ComponentModel.DataAnnotations;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public enum MeshCurvatureMethod { Stored, Dihedral, Laplacian, Approximation }

public closed record CurvatureSubject {
    public sealed record OnSurface(Surface Surface, Seq<Point2d> At) : CurvatureSubject;
    public sealed record OnSubD(SubD SubD, Seq<SubDComponentParameter> At) : CurvatureSubject {
        public SubD.ExtraordinaryVertexCurvature Extraordinary { get; init; }
    }
    public sealed record OnMesh(Mesh Mesh) : CurvatureSubject {
        public bool Laplacian { get; init; }

        public IO<(MeshCurvatureMethod Method, Seq<Option<SurfaceCurvature>> Vertices)> Sampled(Option<MeshCurvatureMethod> method = default)
            => Calls.OnGeometry([Mesh], IO.lift(() => Conversions.Known(method.IfNone(() =>
                    Laplacian ? MeshCurvatureMethod.Laplacian
                    : Mesh.HasPrincipalCurvatures ? MeshCurvatureMethod.Stored
                    : Native.Available ? MeshCurvatureMethod.Dihedral : MeshCurvatureMethod.Approximation))
                .Bind(selected => Read(selected).Map(values => (selected, values)))));

        public IO<(MeshCurvatureMethod Method, MeshField Field)> Field(Func<SurfaceCurvature, double> evaluate, Option<MeshCurvatureMethod> method = default)
            => Calls.OnGeometry([Mesh],
                (from samples in Scopes.Captured(Sampled(method), static samples => samples.Vertices.Somes().AsEnumerable())
                 let values = samples.Vertices.Map(sample => sample.Bind(value => Conversions.Present(evaluate(value)))).Strict()
                 from field in IO.lift(MeshField.Validated(Mesh, MeshVertexSpace.Vertex, values))
                 select (samples.Method, field)).Bracket());

        private Fin<Seq<Option<SurfaceCurvature>>> Read(MeshCurvatureMethod method)
            => method switch {
                MeshCurvatureMethod.Stored => Mesh.HasPrincipalCurvatures ? Principal(Mesh, negate: false) : Fault.Of(RhinoReason.Missing, method),
                MeshCurvatureMethod.Approximation => Approximated(Mesh),
                MeshCurvatureMethod.Dihedral or MeshCurvatureMethod.Laplacian =>
                    Native.Available ? Computed(Mesh, method is MeshCurvatureMethod.Laplacian) : Fault.Of(RhinoReason.Unavailable, method),
            };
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
            OnSurface of => Calls.OnGeometry([of.Surface], Scopes.Transfer(of.At.Map((uv, index) => IO.lift(() => of.Surface.Within(uv, index).Map(at =>
                of.Surface.IsAtSingularity(at.X, at.Y, exact: false)
                    || (of.Surface is BrepFace face && face.IsPointOnFace(at.X, at.Y, conditions.Tolerances.Absolute) is PointFaceRelation.Exterior)
                    ? Option<SurfaceCurvature>.None
                    : Checked(of.Surface.CurvatureAt(at.X, at.Y), of.Surface is BrepFace { OrientationIsReversed: true })))))),
            OnSubD of => Calls.OnGeometry([of.SubD], Scopes.Transfer(of.At.Map(parameter => IO.lift(() =>
                Checked(SurfaceCurvature.CreateFromSubD(of.SubD, parameter, of.Extraordinary)))))),
            OnMesh of => of.Sampled().Map(static samples => samples.Vertices),
        };

    private static Option<SurfaceCurvature> Checked(SurfaceCurvature? curvature, bool reverse = false)
        => Optional(curvature).Map(held => reverse && held.IsSet ? Reversed(held) : held)
            .Bind(static sample => sample.IsSet ? Some(sample) : fun(sample.Dispose)().Return(Option<SurfaceCurvature>.None));

    private static SurfaceCurvature Reversed(SurfaceCurvature source) {
        using SurfaceCurvature held = source;
        Vector3d across = held.Direction(0);
        return held.UVPoint.IsValid && Plane.CreateFromFrame(held.Point, across, Vector3d.CrossProduct(across, held.Normal)) is { IsValid: true } frame
            ? SurfaceCurvature.Create(-held.Kappa(0), -held.Kappa(1), held.UVPoint, frame)
            : SurfaceCurvature.CreateFromPrincipalCurvatures(-held.Kappa(0), -held.Kappa(1));
    }

    private static Fin<Seq<Option<SurfaceCurvature>>> Principal(Mesh mesh, bool negate)
        => Fault.Unless(mesh.PrincipalCurvatures.Count == mesh.Vertices.Count, RhinoReason.Mismatched, (mesh.PrincipalCurvatures.Count, mesh.Vertices.Count))
            .Map(_ => toSeq(mesh.PrincipalCurvatures).Map(curvature => Checked(curvature, negate)).Strict());

    private static Fin<Seq<Option<SurfaceCurvature>>> Approximated(Mesh mesh) {
        Fin<Seq<double>> Values(CurvatureStyle style) => mesh.ComputeCurvatureApproximation((int)style, out double[] values) ? toSeq(values) : Fault.Of(RhinoReason.Declined, style);

        return from gaussian in Values(CurvatureStyle.GaussianCurvature)
               from mean in Values(CurvatureStyle.MeanCurvature)
               from complete in Fault.Unless(gaussian.Count == mesh.Vertices.Count && mean.Count == gaussian.Count, RhinoReason.Mismatched, (gaussian.Count, mean.Count))
               select gaussian.Zip(mean, static (k, h) =>
                   from product in Conversions.Present(k)
                   from average in Conversions.Present(h)
                   from curvature in Checked(SurfaceCurvature.CreateFromGaussianAndMeanCurvatures(product, -average))
                   select curvature).Strict();
    }

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Seq<Option<SurfaceCurvature>>> Computed(Mesh mesh, bool laplacian)
        => Native.Geometry<Mesh>((mesh.ObjectType, laplacian), made => {
            rhino_mesh_edit edit = new() { kind = rhino_mesh_edit_kind.compute_curvature, data = new() { uses_laplacian = laplacian } };
            return ModelingNative.rhino_mesh_edit_apply((void*)Interop.NativeGeometryConstPointer(mesh), &edit, (void**)made);
        }, mesh).Bind(static copy => {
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
           from measured in Calls.OnGeometry([.. meshes], IO.lift(() => Conversions.Rows(SharpAngle.Match(
               Some: angle => Mesh.ComputeThickness(meshes, Maximum, angle, token),
               None: () => Mesh.ComputeThickness(meshes, Maximum, token)))))
           from completed in token.Active
           select measured;
}
