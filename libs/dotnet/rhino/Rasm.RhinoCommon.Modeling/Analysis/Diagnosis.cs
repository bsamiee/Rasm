using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public sealed partial class DefectKind {
    public static readonly DefectKind Invalid = new("invalid geometry");
    public static readonly DefectKind ZeroAreaFaces = new("zero-area faces");
    public static readonly DefectKind NakedEdges = new("naked edges");
    public static readonly DefectKind NonManifoldEdges = new("non-manifold edges");
    public static readonly DefectKind ShortEdges = new("extremely short edges");
    public static readonly DefectKind LooseEdges = new("edges joined more loosely than the tolerance");
    public static readonly DefectKind UnroundedEdges = new("edges that did not take their radius");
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

    public override string ToString() => Message;
}

public sealed record Defect<T>(DefectKind Kind, int Count, Seq<ComponentIndex> At, Seq<GeometryEdit<T>> Repair) where T : GeometryBase {
    public Option<double> Gap { get; init; }
}

public sealed record Diagnosis<T>(Option<string> Log, Seq<Defect<T>> Defects) where T : GeometryBase {
    public EditSequence<T> Repair => new(Defects.Bind(static defect => defect.Repair).Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Diagnosis {
    private static readonly Seq<DefectKind> s_edges = [DefectKind.NakedEdges, DefectKind.NonManifoldEdges, DefectKind.ShortEdges, DefectKind.LooseEdges];

    // --- [FAMILIES]

    public static IO<Diagnosis<Mesh>> Of(Conditions conditions, Mesh mesh)
        => Repaired(conditions, mesh, kind => kind.SwitchPartially<double, Seq<GeometryEdit<Mesh>>>(conditions.Tolerances.Absolute,
            @default: static (_, _) => [],
            invalid: static _ => [new MeshEdit.Rebuild()],
            zeroAreaFaces: static _ => [MeshEdit.CullZeroAreaFaces],
            duplicateFaces: static _ => [MeshEdit.CullDuplicateFaces],
            nonManifoldEdges: static _ => [MeshEdit.CullHangingFaces],
            shortEdges: static tolerance => [new MeshEdit.CollapseFaces { EdgesBelow = tolerance }],
            nakedEdges: static tolerance => [new MeshEdit.Align(tolerance) { OnlyNaked = true }, new MeshEdit.FillHoles()],
            invalidNgons: static _ => [new MeshEdit.RemoveNgons { InvalidOnly = true }],
            unusedVertices: static _ => [MeshEdit.CullUnusedVertices],
            randomNormals: static _ => [MeshEdit.UnifyNormals, MeshEdit.FaceOutward],
            inwardSolid: static _ => [MeshEdit.FaceOutward],
            badNormals: static _ => [MeshEdit.ComputeNormals]));

    public static IO<Diagnosis<Brep>> Of(Conditions conditions, Brep brep)
        => Repaired(conditions, brep, static kind => kind.SwitchPartially<Seq<GeometryEdit<Brep>>>(
            @default: static _ => [],
            invalid: static () => [BrepEdit.Repair],
            nakedEdges: static () => [BrepEdit.JoinNakedEdges],
            shortEdges: static () => [BrepEdit.RemoveMicroEdges],
            inwardSolid: static () => [BrepEdit.Flip]));

    public static IO<Diagnosis<Curve>> Of(Conditions conditions, Curve curve)
        => Repaired(conditions, curve, static kind => kind.SwitchPartially<Seq<GeometryEdit<Curve>>>(
            @default: static _ => [], invalid: static () => [CurveEdit.Repair], openCurve: static () => [CurveEdit.MakeClosed]));

    public static IO<Diagnosis<GeometryBase>> Of(Conditions conditions, GeometryBase geometry) => Repaired(conditions, geometry, static _ => []);

    private static IO<Diagnosis<T>> Repaired<T>(Conditions conditions, T geometry, Func<DefectKind, Seq<GeometryEdit<T>>> repairs) where T : GeometryBase
        => Operations.Detached(Seq(geometry), held =>
            from validity in IO.lift(() => (Valid: held[0].IsValidWithLog(out string log), Log: Conversions.Present(log)))
            from family in held[0] switch {
                Mesh mesh => IO.lift(() => Meshed(mesh)),
                Brep brep when validity.Valid => IO.lift(() => (Logs: Seq<string>(), Rows: s_edges
                    .Map(kind => (Kind: kind, At: Components(ComponentIndexType.BrepEdge, Edges(conditions.Tolerances.Absolute, brep, kind).Map(static edge => edge.EdgeIndex))))
                    .Map(static row => (row.Kind, row.At.Count, row.At))
                    .Add((DefectKind.InwardSolid, brep.SolidOrientation is BrepSolidOrientation.Inward ? 1 : 0, [])))),
                Curve curve => IO.lift(() => (Logs: Seq<string>(), Rows: Curves(conditions.Tolerances, curve))),
                _ => IO.pure((Logs: Seq<string>(), Rows: Seq<(DefectKind Kind, int Count, Seq<ComponentIndex> At)>())),
            }
            let rows = validity.Valid ? family.Rows : (Kind: DefectKind.Invalid, Count: 1, At: Seq<ComponentIndex>()).Cons(family.Rows)
            from gap in IO.lift(() => validity.Valid && held[0] is Brep solid ? Gap(solid) : None)
            select new Diagnosis<T>(Conversions.Present(string.Join(Environment.NewLine, validity.Log.ToSeq() + family.Logs)),
                rows.Filter(static row => row.Count > 0).Map(row => new Defect<T>(row.Kind, row.Count, row.At, repairs(row.Kind)) {
                    Gap = gap.Filter(_ => row.Kind == DefectKind.NakedEdges),
                }).Strict()));

    // --- [DEFECTS]

    private static (Seq<string> Logs, Seq<(DefectKind Kind, int Count, Seq<ComponentIndex> At)> Rows) Meshed(Mesh mesh) {
        using TextLog log = new();
        MeshCheckParameters counts = MeshCheckParameters.Defaults();
        _ = mesh.Check(log, ref counts);
        Seq<(int Edge, int Faces)> edges = counts.NakedEdgeCount + counts.NonManifoldEdgeCount > 0
            ? toSeq(ParallelEnumerable.Range(0, mesh.TopologyEdges.Count).AsOrdered()
                .Select(edge => (Edge: edge, Faces: mesh.TopologyEdges.GetConnectedFaces(edge).Length)).Where(static edge => edge.Faces is 1 or > 2)).Strict()
            : [];
        return (Conversions.Present(log.ToString()).ToSeq(), [
            (DefectKind.ZeroAreaFaces, counts.DegenerateFaceCount, counts.DegenerateFaceCount > 0 && mesh.Faces.GetZeroAreaFaces(out int[] whole, out int[] partial)
                ? Components(ComponentIndexType.MeshFace, Conversions.Rows(whole) + Conversions.Rows(partial)) : []),
            (DefectKind.DuplicateFaces, counts.DuplicateFaceCount,
                counts.DuplicateFaceCount > 0 ? Components(ComponentIndexType.MeshFace, Conversions.Rows(mesh.Faces.GetDuplicateFaces())) : []),
            (DefectKind.NonManifoldEdges, counts.NonManifoldEdgeCount,
                Components(ComponentIndexType.MeshTopologyEdge, edges.Filter(static edge => edge.Faces >= 3).Map(static edge => edge.Edge))),
            (DefectKind.ShortEdges, counts.ExtremelyShortEdgeCount, []),
            (DefectKind.NakedEdges, counts.NakedEdgeCount,
                Components(ComponentIndexType.MeshTopologyEdge, edges.Filter(static edge => edge.Faces is 1).Map(static edge => edge.Edge))),
            (DefectKind.DisjointPieces, counts.DisjointMeshCount > 1 ? counts.DisjointMeshCount : 0, []),
            (DefectKind.SelfIntersections, counts.SelfIntersectingPairsCount, counts.SelfIntersectingPairsCount > 0
                ? Components(ComponentIndexType.MeshFace, Conversions.Rows(mesh.Faces.GetClashingFacePairs(counts.SelfIntersectingPairsCount))
                    .Bind(static pair => Seq(pair.I, pair.J)).Distinct()) : []),
            (DefectKind.InvalidNgons, counts.InvalidNgonCount, counts.InvalidNgonCount > 0
                ? Components(ComponentIndexType.MeshNgon, toSeq(Range(0, mesh.Ngons.Count)).Filter(ngon => mesh.Ngons.IsValid(ngon) is 0u)) : []),
            (DefectKind.UnusedVertices, counts.UnusedVertexCount, counts.UnusedVertexCount > 0
                ? Components(ComponentIndexType.MeshVertex, toSeq(Range(0, mesh.Vertices.Count)).Filter(index => mesh.Vertices.GetVertexFaces(index) is null or [])) : []),
            (DefectKind.RandomNormals, counts.RandomFaceNormalCount, []),
            (DefectKind.InwardSolid, mesh.SolidOrientation() < 0 ? 1 : 0, []),
            (DefectKind.BadNormals, counts.NonUnitVectorNormalCount + counts.ZeroLengthNormalCount + counts.VertexFaceNormalsDifferCount, []),
        ]);
    }

    private static Seq<(DefectKind Kind, int Count, Seq<ComponentIndex> At)> Curves(Tolerances tolerances, Curve curve)
        => [
            (DefectKind.ShortCurve, curve.IsShort(tolerances.Absolute) ? 1 : 0, []),
            curve.IsClosed
                ? (DefectKind.SeamKink, curve.IsContinuous(Continuity.G1_locus_continuous, curve.Domain.T1) ? 0 : 1, [])
                : (DefectKind.OpenCurve, curve.IsClosable(tolerances.Absolute) ? 1 : 0, []),
        ];

    private static Option<double> Gap(Brep brep) {
        Seq<BrepEdge> open = toSeq(brep.Edges).Filter(static edge => edge.Valence is EdgeAdjacency.Naked).Strict();
        return Conversions.Present(open.Count > 1, open.Map(Across).Max(0d));

        double Across(BrepEdge edge) {
            Point3d middle = edge.PointAt(edge.Domain.Mid);
            return open.Filter(other => other.EdgeIndex != edge.EdgeIndex)
                .Choose(other => Conversions.Present(other.ClosestPoint(middle, out double at), other.PointAt(at).DistanceTo(middle))).Min(double.PositiveInfinity);
        }
    }

    internal static Seq<Finding> Located(double tolerance, Seq<Brep> breps, params Seq<DefectKind> kinds)
        => Finding.Locations(kinds.Map(kind =>
            (kind, breps.Bind(brep => Edges(tolerance, brep, kind)).Map(static edge => edge.PointAt(edge.Domain.Mid)).Strict())).Strict());

    private static Seq<BrepEdge> Edges(double tolerance, Brep brep, DefectKind kind)
        => toSeq(brep.Edges).Filter(edge => kind.SwitchPartially<(BrepEdge Edge, double Tolerance), bool>((edge, tolerance),
            @default: static (_, _) => false,
            nakedEdges: static held => held.Edge.Valence is EdgeAdjacency.Naked,
            nonManifoldEdges: static held => held.Edge.Valence is EdgeAdjacency.NonManifold,
            shortEdges: static held => held.Edge.IsShort(held.Tolerance),
            looseEdges: static held => held.Edge.Tolerance > held.Tolerance)).Strict();

    private static Seq<ComponentIndex> Components(ComponentIndexType kind, Seq<int> indices) => indices.Map(index => new ComponentIndex(kind, index)).Strict();
}
