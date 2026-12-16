using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class DefectKind {
    public static readonly DefectKind Invalid = new("invalid geometry");
    public static readonly DefectKind ZeroAreaFaces = new("zero-area faces");
    public static readonly DefectKind NakedEdges = new("naked edges");
    public static readonly DefectKind NonManifoldEdges = new("non-manifold edges");
    public static readonly DefectKind ShortEdges = new("extremely short edges");
    public static readonly DefectKind BadNormals = new("bad normals");
    public static readonly DefectKind DuplicateFaces = new("duplicate faces");
    public static readonly DefectKind RandomNormals = new("randomly oriented face normals");
    public static readonly DefectKind DisjointPieces = new("disjoint pieces");
    public static readonly DefectKind UnusedVertices = new("unused vertices");
    public static readonly DefectKind SelfIntersections = new("self-intersecting faces");
    public static readonly DefectKind BadIntersections = new("intersections ending inside both surfaces");
    public static readonly DefectKind InvalidNgons = new("invalid ngons");
    public static readonly DefectKind InwardSolid = new("solid oriented inward");
    public static readonly DefectKind ShortCurve = new("curve shorter than tolerance");
    public static readonly DefectKind OpenCurve = new("closable open curve");
    public static readonly DefectKind SeamKink = new("kink at the closed seam");

    public string Message { get; }
}

public sealed record Defect<T>(DefectKind Kind, int Count, Seq<ComponentIndex> At, Seq<GeometryEdit<T>> Repair) where T : GeometryBase;

public sealed record Diagnosis<T>(Option<string> Log, Seq<Defect<T>> Defects) where T : GeometryBase {
    public Recipe<T> Repair => new(Defects.Bind(static defect => defect.Repair).Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Diagnosis {

    // --- [FAMILIES]

    public static IO<Diagnosis<Mesh>> Of(Conditions conditions, Mesh mesh)
        => Repaired(conditions, mesh, [
            (DefectKind.ZeroAreaFaces, new MeshEdit.CullDegenerate { ZeroArea = true }),
            (DefectKind.NakedEdges, new MeshEdit.FillHoles()),
            (DefectKind.ShortEdges, new MeshEdit.Collapse(new FaceCollapse.Length(conditions.Tolerances.Absolute))),
            (DefectKind.BadNormals, new MeshEdit.ComputeNormals()),
            (DefectKind.DuplicateFaces, new MeshEdit.CullDuplicates()),
            (DefectKind.RandomNormals, new MeshEdit.UnifyNormals()),
            (DefectKind.UnusedVertices, new MeshEdit.CullUnused()),
            (DefectKind.InvalidNgons, new MeshEdit.RemoveNgons { InvalidOnly = true }),
            (DefectKind.InwardSolid, new MeshEdit.Flip()),
        ]);

    public static IO<Diagnosis<Brep>> Of(Conditions conditions, Brep brep)
        => Repaired(conditions, brep, [(DefectKind.Invalid, new BrepEdit.Repair()), (DefectKind.NakedEdges, new BrepEdit.JoinNaked()), (DefectKind.InwardSolid, new BrepEdit.Flip())]);

    public static IO<Diagnosis<Curve>> Of(Conditions conditions, Curve curve)
        => Repaired(conditions, curve, [(DefectKind.Invalid, new CurveEdit.Repair()), (DefectKind.OpenCurve, new CurveEdit.Close())]);

    public static IO<Diagnosis<GeometryBase>> Of(Conditions conditions, GeometryBase geometry) => Repaired(conditions, geometry, []);

    private static IO<Diagnosis<T>> Repaired<T>(Conditions conditions, T geometry, Seq<(DefectKind Kind, GeometryEdit<T> Edit)> repairs) where T : GeometryBase
        => Products.OnGeometry([geometry],
            from validity in IO.lift(() => (Valid: geometry.IsValidWithLog(out string log), Log: Conversions.Present(log)))
            from family in geometry switch {
                Mesh mesh => MeshManifold.Of(mesh).Bind(manifold => IO.lift(() => Meshed(mesh, manifold))),
                Brep brep => IO.lift(() => Breps(brep)),
                Curve curve => IO.lift(() => (Logs: Seq<string>(), Rows: Curves(conditions.Tolerances, curve))),
                _ => IO.pure((Logs: Seq<string>(), Rows: Seq<(DefectKind Kind, int Count, Seq<ComponentIndex> At)>())),
            }
            let rows = validity.Valid ? family.Rows : (Kind: DefectKind.Invalid, Count: 1, At: Seq<ComponentIndex>()).Cons(family.Rows)
            let edits = repairs.ToLookup(static pair => pair.Kind, static pair => pair.Edit)
            select new Diagnosis<T>(Conversions.Present(string.Join(Environment.NewLine, validity.Log.ToSeq() + family.Logs)),
                rows.Filter(static row => row.Count > 0).Map(row => new Defect<T>(row.Kind, row.Count, row.At, toSeq(edits[row.Kind]))).Strict()));

    // --- [DEFECTS]

    private static (Seq<string> Logs, Seq<(DefectKind Kind, int Count, Seq<ComponentIndex> At)> Rows) Meshed(Mesh mesh, MeshManifold manifold) {
        using TextLog log = new();
        MeshCheckParameters counts = MeshCheckParameters.Defaults();
        _ = mesh.Check(log, ref counts);
        Seq<(int Edge, int Faces)> edges = counts.NakedEdgeCount + counts.NonManifoldEdgeCount > 0
            ? toSeq(Range(0, mesh.TopologyEdges.Count)).Map(edge => (edge, mesh.TopologyEdges.GetConnectedFaces(edge).Length)).Strict()
            : [];
        return (Conversions.Present(log.ToString()).ToSeq(), [
            (DefectKind.ZeroAreaFaces, counts.DegenerateFaceCount, counts.DegenerateFaceCount > 0 && mesh.Faces.GetZeroAreaFaces(out int[] whole, out int[] partial)
                ? Components(ComponentIndexType.MeshFace, Conversions.Rows(whole) + Conversions.Rows(partial)) : []),
            (DefectKind.NakedEdges, counts.NakedEdgeCount, Components(ComponentIndexType.MeshTopologyEdge, edges.Filter(static edge => edge.Faces is 1).Map(static edge => edge.Edge))),
            (DefectKind.NonManifoldEdges, counts.NonManifoldEdgeCount, Components(ComponentIndexType.MeshTopologyEdge, edges.Filter(static edge => edge.Faces >= 3).Map(static edge => edge.Edge))),
            (DefectKind.ShortEdges, counts.ExtremelyShortEdgeCount, []),
            (DefectKind.BadNormals, counts.NonUnitVectorNormalCount + counts.ZeroLengthNormalCount + counts.VertexFaceNormalsDifferCount, []),
            (DefectKind.DuplicateFaces, counts.DuplicateFaceCount, counts.DuplicateFaceCount > 0 ? Components(ComponentIndexType.MeshFace, Conversions.Rows(mesh.Faces.GetDuplicateFaces())) : []),
            (DefectKind.RandomNormals, counts.RandomFaceNormalCount, []),
            (DefectKind.DisjointPieces, counts.DisjointMeshCount > 1 ? counts.DisjointMeshCount : 0, []),
            (DefectKind.UnusedVertices, counts.UnusedVertexCount, counts.UnusedVertexCount > 0
                ? Components(ComponentIndexType.MeshVertex, toSeq(Range(0, mesh.Vertices.Count)).Filter(index => mesh.Vertices.GetVertexFaces(index) is null or [])) : []),
            (DefectKind.SelfIntersections, counts.SelfIntersectingPairsCount, counts.SelfIntersectingPairsCount > 0
                ? Components(ComponentIndexType.MeshFace, Conversions.Rows(mesh.Faces.GetClashingFacePairs(counts.SelfIntersectingPairsCount))
                    .Bind(static pair => Seq(pair.I, pair.J)).Distinct()) : []),
            (DefectKind.InvalidNgons, counts.InvalidNgonCount, counts.InvalidNgonCount > 0
                ? Components(ComponentIndexType.MeshNgon, toSeq(Range(0, mesh.Ngons.Count)).Filter(ngon => mesh.Ngons.IsValid(ngon) is 0u)) : []),
            (DefectKind.InwardSolid, manifold is MeshManifold.Solid { Outward: false } ? 1 : 0, []),
        ]);
    }

    private static (Seq<string> Logs, Seq<(DefectKind Kind, int Count, Seq<ComponentIndex> At)> Rows) Breps(Brep brep) {
        System.Linq.ILookup<EdgeAdjacency, ComponentIndex> edges = brep.Edges.ToLookup(static edge => edge.Valence, static edge => new ComponentIndex(ComponentIndexType.BrepEdge, edge.EdgeIndex));
        Seq<ComponentIndex> naked = toSeq(edges[EdgeAdjacency.Naked]).Strict();
        Seq<ComponentIndex> nonManifold = toSeq(edges[EdgeAdjacency.NonManifold]).Strict();
        _ = brep.IsValidTopology(out string topology);
        _ = brep.IsValidGeometry(out string shape);
        _ = brep.IsValidTolerancesAndFlags(out string flags);
        return (Seq(Conversions.Present(topology), Conversions.Present(shape), Conversions.Present(flags)).Somes().Strict(), [
            (DefectKind.NakedEdges, naked.Count, naked),
            (DefectKind.NonManifoldEdges, nonManifold.Count, nonManifold),
            (DefectKind.InwardSolid, brep.SolidOrientation is BrepSolidOrientation.Inward ? 1 : 0, []),
        ]);
    }

    private static Seq<(DefectKind Kind, int Count, Seq<ComponentIndex> At)> Curves(Tolerances tolerances, Curve curve)
        => [
            (DefectKind.ShortCurve, curve.IsShort(tolerances.Absolute) ? 1 : 0, []),
            curve.IsClosed
                ? (DefectKind.SeamKink, curve.IsContinuous(Continuity.G1_locus_continuous, curve.Domain.T1) ? 0 : 1, [])
                : (DefectKind.OpenCurve, curve.IsClosable(tolerances.Absolute) ? 1 : 0, []),
        ];

    private static Seq<ComponentIndex> Components(ComponentIndexType kind, Seq<int> indices) => indices.Map(index => new ComponentIndex(kind, index)).Strict();
}
