using System.ComponentModel;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeshCurvatureMethod { Stored, Dihedral, Laplacian, Approximation }

[Description("How a shape bends at places on it, seen from the side its normals look to. A singular place, or one beside a trimmed face, has no curvature")]
public sealed record Curvature {
    [Description("Reading of a mesh. Unless stated, what the mesh stores, else the best this system can work out")]
    public Option<MeshCurvatureMethod> Method { get; init; }

    public SubD.ExtraordinaryVertexCurvature Extraordinary { get; init; }

    // --- [PLACES]

    [Description("At the places of a surface, a solid, a SubD or a mesh nearest to the points")]
    public IO<Seq<Option<SurfaceCurvature>>> At(Conditions conditions, GeometryBase shape, Seq<Point3d> points)
        => Calls.OnGeometry([shape], shape switch {
            SubD subd => IO.lift(() => Calls.Each(points, (point, index) => Fault.Unless(subd.ClosestPoint(point, out _, out SubDComponentParameter on), RhinoReason.Declined, point, index).Map(_ => on)))
                .Bind(places => At(subd, places)),
            Mesh mesh => (
                from sampled in Scopes.Captured(Vertices(mesh), static read => read.Vertices.Somes().AsEnumerable())
                from found in Scopes.Transfer(points.Map(point => IO.lift(() => Blended(sampled.Vertices, mesh, mesh.ClosestMeshPoint(point, 0d)))))
                select found).Bracket(),
            Surface surface and not (BrepFace or Extrusion) => At(conditions, surface, points.Map(static GeometryAddress (point) => point)),
            _ => BrepConversion.Scoped(shape).Bind(brep => Scopes.Transfer(points.Map((point, index) => IO.lift(() =>
                from face in brep.ClosestPoint(point, out _, out ComponentIndex component, out _, out _, 0d, out _)
                    ? brep.Faces[component.ComponentIndexType is ComponentIndexType.BrepEdge ? brep.Edges[component.Index].AdjacentFaces()[0] : component.Index]
                    : Fin.Fail<BrepFace>(Fault.Of(RhinoReason.Declined, point, index))
                from at in face.Parameter(point, index)
                select Sampled(conditions.Tolerances, face, at))))).Bracket(),
        });

    public IO<Seq<Option<SurfaceCurvature>>> At(Conditions conditions, Surface surface, Seq<GeometryAddress> places)
        => Calls.OnGeometry([surface], Scopes.Transfer(places.Map((place, index) => IO.lift(() => surface.Parameter(place, index).Map(at => Sampled(conditions.Tolerances, surface, at))))));

    public IO<Seq<Option<SurfaceCurvature>>> At(SubD subd, Seq<SubDComponentParameter> places)
        => Calls.OnGeometry([subd], Scopes.Transfer(places.Map(place => IO.lift(() => Checked(SurfaceCurvature.CreateFromSubD(subd, place, Extraordinary))))));

    private static Option<SurfaceCurvature> Sampled(Tolerances tolerances, Surface surface, Point2d at)
        => surface.IsAtSingularity(at.X, at.Y, exact: false) || (surface is BrepFace face && face.IsPointOnFace(at.X, at.Y, tolerances.Absolute) is PointFaceRelation.Exterior)
            ? None
            : Checked(surface.CurvatureAt(at.X, at.Y), surface is BrepFace { OrientationIsReversed: true });

    private static Option<SurfaceCurvature> Blended(Seq<Option<SurfaceCurvature>> vertices, Mesh mesh, MeshPoint? place)
        => from at in Optional(place)
           let face = mesh.Faces[at.FaceIndex]
           from corners in toSeq(at.T.Index().Where(static weight => weight.Item is not 0d)).Traverse(weight => vertices[face[weight.Index]].Map(held => (held.Gaussian, held.Mean, Weight: weight.Item))).As()
           from blended in Checked(SurfaceCurvature.CreateFromGaussianAndMeanCurvatures(
               corners.Sum(static corner => corner.Weight * corner.Gaussian), corners.Sum(static corner => corner.Weight * corner.Mean)))
           select blended;

    // --- [MESHES]

    public IO<(MeshCurvatureMethod Method, Seq<Option<SurfaceCurvature>> Vertices)> Vertices(Mesh mesh)
        => Calls.OnGeometry([mesh], IO.lift(() =>
            from method in Conversions.Known(Method.IfNone(() => mesh.HasPrincipalCurvatures ? MeshCurvatureMethod.Stored
                : Native.Available ? MeshCurvatureMethod.Dihedral : MeshCurvatureMethod.Approximation))
            from read in method switch {
                MeshCurvatureMethod.Stored => mesh.HasPrincipalCurvatures ? Principal(mesh, negate: false) : Fault.Of(RhinoReason.Missing, method),
                MeshCurvatureMethod.Approximation => Approximated(mesh),
                MeshCurvatureMethod.Dihedral or MeshCurvatureMethod.Laplacian =>
                    Native.Available ? Computed(mesh, method is MeshCurvatureMethod.Laplacian) : Fault.Of(RhinoReason.Unavailable, method),
            }
            select (method, read)));

    public IO<(MeshCurvatureMethod Method, MeshField Field)> Field(Mesh mesh, Func<SurfaceCurvature, double> evaluate)
        => Calls.OnGeometry([mesh],
            (from samples in Scopes.Captured(Vertices(mesh), static samples => samples.Vertices.Somes().AsEnumerable())
             let values = samples.Vertices.Map(sample => sample.Bind(value => Conversions.Present(evaluate(value)))).Strict()
             from field in IO.lift(MeshField.Validated(mesh, MeshVertexSpace.Vertex, values))
             select (samples.Method, field)).Bracket());

    public static IO<MeshCurvatureStats> Statistics(CurvatureStyle style, params Seq<Mesh> meshes)
        => Calls.OnGeometry(meshes.Map(static GeometryBase (mesh) => mesh),
            from known in IO.lift(Conversions.Known(style))
            from present in IO.lift(() => Fault.Unless(meshes.Exists(static mesh => mesh.HasPrincipalCurvatures), RhinoReason.Missing, nameof(Mesh.PrincipalCurvatures)))
            from stats in Calls.Of(() => MeshCurvatureStats.CreateFromMeshes(meshes, known))
            select stats);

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
            return ModelingNative.rhino_mesh_edit_apply((ON_Geometry*)Interop.NativeGeometryConstPointer(mesh), &edit, (ON_Geometry**)made);
        }, mesh).Bind(static copy => {
            using Mesh computed = copy;
            return Principal(computed, negate: true);
        });
}
