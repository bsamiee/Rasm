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
        => Products.OnGeometry([geometry], Found(conditions.Tolerances, geometry)).Map(found => new Diagnosis<T>(found.Log, found.Rows
            .Map(row => new Defect<T>(row.Kind, row.Count, row.At, repairs.Filter(repair => repair.Kind == row.Kind).Map(static repair => repair.Edit).Strict()))
            .Strict()));

    // --- [DEFECTS]

    private static IO<(Option<string> Log, Seq<(DefectKind Kind, int Count, Seq<ComponentIndex> At)> Rows)> Found(Tolerances tolerances, GeometryBase geometry)
        => from validity in IO.lift(() => (Valid: geometry.IsValidWithLog(out string log), Log: Conversions.Present(log)))
           from family in geometry switch {
               Mesh mesh => Meshed(mesh),
               Brep brep => IO.lift(() => Breps(brep)),
               Curve curve => IO.lift(() => Curves(tolerances, curve)),
               _ => IO.pure((Logs: Seq<string>(), Rows: Seq<(DefectKind Kind, int Count, Func<Seq<ComponentIndex>> At)>())),
           }
           select (
               Log: Conversions.Present(string.Join(Environment.NewLine, validity.Log.ToSeq() + family.Logs)),
               Rows: (Seq<(DefectKind Kind, int Count, Func<Seq<ComponentIndex>> At)>((DefectKind.Invalid, validity.Valid ? 0 : 1, Unlocated)) + family.Rows)
                   .Filter(static row => row.Count > 0)
                   .Map(static row => (row.Kind, row.Count, At: row.At()))
                   .Strict());

    private static IO<(Seq<string> Logs, Seq<(DefectKind Kind, int Count, Func<Seq<ComponentIndex>> At)> Rows)> Meshed(Mesh mesh)
        => from checkedMesh in IO.lift(() => Checked(mesh))
           from manifold in MeshManifold.Of(mesh)
           let counts = checkedMesh.Counts
           let edges = new Lazy<Seq<(int Edge, int Faces)>>(() => toSeq(Range(0, mesh.TopologyEdges.Count)).Map(edge => (Edge: edge, Faces: mesh.TopologyEdges.GetConnectedFaces(edge).Length)).Strict())
           select (checkedMesh.Logs, Seq<(DefectKind Kind, int Count, Func<Seq<ComponentIndex>> At)>(
               (DefectKind.ZeroAreaFaces, counts.DegenerateFaceCount,
                   () => mesh.Faces.GetZeroAreaFaces(out int[] whole, out int[] partial) ? Components(ComponentIndexType.MeshFace, toSeq(whole) + toSeq(partial)) : []),
               (DefectKind.NakedEdges, counts.NakedEdgeCount, () => Components(ComponentIndexType.MeshTopologyEdge, edges.Value.Filter(static edge => edge.Faces is 1).Map(static edge => edge.Edge))),
               (DefectKind.NonManifoldEdges, counts.NonManifoldEdgeCount, () => Components(ComponentIndexType.MeshTopologyEdge, edges.Value.Filter(static edge => edge.Faces >= 3).Map(static edge => edge.Edge))),
               (DefectKind.ShortEdges, counts.ExtremelyShortEdgeCount, Unlocated),
               (DefectKind.BadNormals, counts.NonUnitVectorNormalCount + counts.ZeroLengthNormalCount + counts.VertexFaceNormalsDifferCount, Unlocated),
               (DefectKind.DuplicateFaces, counts.DuplicateFaceCount, () => Components(ComponentIndexType.MeshFace, toSeq(mesh.Faces.GetDuplicateFaces()))),
               (DefectKind.RandomNormals, counts.RandomFaceNormalCount, Unlocated),
               (DefectKind.DisjointPieces, counts.DisjointMeshCount > 1 ? counts.DisjointMeshCount : 0, Unlocated),
               (DefectKind.UnusedVertices, counts.UnusedVertexCount, Unlocated),
               (DefectKind.SelfIntersections, counts.SelfIntersectingPairsCount, () => Components(ComponentIndexType.MeshFace,
                   toSeq(mesh.Faces.GetClashingFacePairs(counts.SelfIntersectingPairsCount)).Bind(static pair => Seq(pair.I, pair.J)).Distinct())),
               (DefectKind.InvalidNgons, counts.InvalidNgonCount, () => Components(ComponentIndexType.MeshNgon, toSeq(Range(0, mesh.Ngons.Count)).Filter(ngon => mesh.Ngons.IsValid(ngon) is 0u))),
               (DefectKind.InwardSolid, manifold is MeshManifold.Solid { Outward: false } ? 1 : 0, Unlocated)));

    private static (Seq<string> Logs, MeshCheckParameters Counts) Checked(Mesh mesh) {
        using TextLog log = new();
        MeshCheckParameters counts = MeshCheckParameters.Defaults();
        _ = mesh.Check(log, ref counts);
        return (Conversions.Present(log.ToString()).ToSeq(), counts);
    }

    private static (Seq<string> Logs, Seq<(DefectKind Kind, int Count, Func<Seq<ComponentIndex>> At)> Rows) Breps(Brep brep) {
        Seq<(EdgeAdjacency Valence, int Edge)> edges = toSeq(brep.Edges).Map(static edge => (edge.Valence, Edge: edge.EdgeIndex)).Strict();
        return (
            Seq(brep.IsValidTopology(out string topology) ? None : Conversions.Present(topology),
                brep.IsValidGeometry(out string shape) ? None : Conversions.Present(shape),
                brep.IsValidTolerancesAndFlags(out string flags) ? None : Conversions.Present(flags)).Somes().Strict(),
            Seq<(DefectKind Kind, int Count, Func<Seq<ComponentIndex>> At)>(
                (DefectKind.NakedEdges, edges.Count(static edge => edge.Valence is EdgeAdjacency.Naked),
                    () => Components(ComponentIndexType.BrepEdge, edges.Filter(static edge => edge.Valence is EdgeAdjacency.Naked).Map(static edge => edge.Edge))),
                (DefectKind.NonManifoldEdges, edges.Count(static edge => edge.Valence is EdgeAdjacency.NonManifold),
                    () => Components(ComponentIndexType.BrepEdge, edges.Filter(static edge => edge.Valence is EdgeAdjacency.NonManifold).Map(static edge => edge.Edge))),
                (DefectKind.InwardSolid, brep.SolidOrientation is BrepSolidOrientation.Inward ? 1 : 0, Unlocated)));
    }

    private static (Seq<string> Logs, Seq<(DefectKind Kind, int Count, Func<Seq<ComponentIndex>> At)> Rows) Curves(Tolerances tolerances, Curve curve)
        => ([], [
            (DefectKind.ShortCurve, curve.IsShort(tolerances.Absolute) ? 1 : 0, Unlocated),
            (DefectKind.OpenCurve, !curve.IsClosed && curve.IsClosable(tolerances.Absolute) ? 1 : 0, Unlocated),
            (DefectKind.SeamKink, curve.IsClosed && !curve.IsContinuous(Continuity.G1_locus_continuous, curve.Domain.T1) ? 1 : 0, Unlocated),
        ]);

    private static Seq<ComponentIndex> Unlocated() => [];

    private static Seq<ComponentIndex> Components(ComponentIndexType kind, Seq<int> indices) => indices.Map(index => new ComponentIndex(kind, index)).Strict();
}
