using System.ComponentModel.DataAnnotations;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CurvatureSubject {
    public sealed record OnSurface(Surface Surface, Seq<Point2d> At) : CurvatureSubject;
    public sealed record OnSubD(SubD SubD, Seq<SubDComponentParameter> At) : CurvatureSubject {
        public SubD.ExtraordinaryVertexCurvature Extraordinary { get; init; }
    }
    public sealed record OnMesh(Mesh Mesh) : CurvatureSubject {
        public bool Laplacian { get; init; }
    }

    // --- [RUN]

    public IO<Seq<Option<SurfaceCurvature>>> Run(Conditions conditions)
        => this switch {
            OnSurface of => Products.OnGeometry([of.Surface], IO.lift(() => of.At.Traverse(of.Surface.Within).As().Map(points => points
                .Map(uv => (of.Surface is BrepFace face && face.IsPointOnFace(uv.X, uv.Y, conditions.Tolerances.Absolute) is PointFaceRelation.Exterior) || of.Surface.IsAtSingularity(uv.X, uv.Y, exact: false)
                    ? None
                    : Optional(of.Surface.CurvatureAt(uv.X, uv.Y)))
                .Strict()))),
            OnSubD of => Products.OnGeometry([of.SubD], IO.lift(() => of.At.Map(parameter => Optional(SurfaceCurvature.CreateFromSubD(of.SubD, parameter, of.Extraordinary))).Strict())),
            OnMesh { Mesh.HasPrincipalCurvatures: true } of => Products.OnGeometry([of.Mesh], IO.lift(() => Principal(of.Mesh))),
            OnMesh of => Products.OnGeometry([of.Mesh], IO.lift(() => Native.Available
                ? Computed(of.Mesh, of.Laplacian)
                : (Approximated(of.Mesh, CurvatureStyle.GaussianCurvature), Approximated(of.Mesh, CurvatureStyle.MeanCurvature))
                    .Apply(static (gaussian, mean) => gaussian.Zip(mean, static (k, h) => (Conversions.Present(k), Conversions.Present(h))
                        .Apply(static (gauss, average) => SurfaceCurvature.CreateFromGaussianAndMeanCurvatures(gauss, -average))
                        .As()
                        .Bind(static made => Optional(made))).Strict()).As())),
        };

    private static Seq<Option<SurfaceCurvature>> Principal(Mesh mesh)
        => toSeq(mesh.PrincipalCurvatures).Map(static curvature => Optional(curvature).Bind(static held => Optional(SurfaceSigned(held)))).Strict();

    private static SurfaceCurvature? SurfaceSigned(SurfaceCurvature stored) {
        using SurfaceCurvature held = stored;
        return SurfaceCurvature.CreateFromGaussianAndMeanCurvatures(held.Gaussian, -held.Mean);
    }

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Seq<Option<SurfaceCurvature>>> Computed(Mesh mesh, bool laplacian)
        => Native.Geometry<Mesh>((mesh.ObjectType, laplacian), made => {
            rasm_rhino_mesh_edit edit = new() { kind = rasm_rhino_mesh_edit_kind.compute_curvature, data = new() { uses_laplacian = laplacian } };
            return ModelingNative.rasm_rhino_mesh_edit_apply((void*)Interop.NativeGeometryConstPointer(mesh), &edit, (void**)made);
        }, mesh).Map(static copy => {
            using Mesh computed = copy;
            return Principal(computed);
        });

    private static Fin<Seq<double>> Approximated(Mesh mesh, CurvatureStyle style)
        => mesh.ComputeCurvatureApproximation((int)style, out double[] values) ? toSeq(values) : Fault.Of(RhinoReason.Declined, style);
}

public sealed record WallThickness([property: Range(double.Epsilon, double.MaxValue)] double Maximum) {
    public Option<double> SharpAngle { get; init; }

    public IO<Seq<MeshThicknessMeasurement>> Run(Seq<Mesh> meshes)
        => from limits in IO.lift((
               Fault.Unless(Validator.TryValidateObject(this, new(this), validationResults: null, validateAllProperties: true), RhinoReason.OutOfRange, Maximum),
               SharpAngle.Traverse(static angle => Fault.Unless(angle is > 0d and <= double.Pi, RhinoReason.OutOfRange, angle)).As()).Apply(static (_, _) => unit).As())
           from token in cancelToken
           from measured in Products.OnGeometry(meshes.Map(static GeometryBase (mesh) => mesh), IO.lift(() => Conversions.Rows(SharpAngle.Match(
               Some: angle => Mesh.ComputeThickness(meshes, Maximum, angle, token),
               None: () => Mesh.ComputeThickness(meshes, Maximum, token)))))
           select measured;
}
