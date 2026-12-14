using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Modeling;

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
    public static readonly DefectKind InvalidNgons = new("invalid ngons");
    public static readonly DefectKind InwardSolid = new("solid oriented inward");
    public static readonly DefectKind ShortCurve = new("curve shorter than tolerance");
    public static readonly DefectKind OpenCurve = new("closable open curve");
    public static readonly DefectKind SeamKink = new("kink at the closed seam");

    public string Message { get; }
}

public sealed record Defect<T>(DefectKind Kind, int Count, Seq<ComponentIndex> At, Seq<Step<T>> Repair) where T : GeometryBase;

public sealed record Diagnosis<T>(Option<string> Log, Seq<Defect<T>> Defects) where T : GeometryBase {
    public Seq<Step<T>> Repair => Defects.Bind(static defect => defect.Repair);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Diagnostics {

    // --- [DIAGNOSIS]

    extension<T>(T geometry) where T : GeometryBase {
        public IO<Diagnosis<T>> Diagnose(Tolerances tolerances)
            => from validity in IO.lift(() => (Valid: geometry.IsValidWithLog(out string log), Log: Conversions.Present(log)))
               let invalid = validity.Valid ? 0 : 1
               from found in geometry switch {
                   Mesh mesh => MeshDefects<T>(tolerances, mesh, invalid),
                   Brep brep => IO.lift(() => BrepDefects<T>(tolerances, brep, invalid)),
                   Curve curve => IO.lift(() => (Logs: Seq<string>(), Defects: CurveDefects<T>(tolerances, curve, invalid))),
                   _ => IO.pure((Logs: Seq<string>(), Defects: Located<T, GeometryBase>([(DefectKind.Invalid, invalid, static () => [], [])]))),
               }
               select new Diagnosis<T>(Conversions.Present(string.Join(Environment.NewLine, validity.Log.ToSeq() + found.Logs)), found.Defects);
    }

    // --- [MESHES]

    private static IO<(Seq<string> Logs, Seq<Defect<T>> Defects)> MeshDefects<T>(Tolerances tolerances, Mesh mesh, int invalid) where T : GeometryBase
        => from checkedMesh in IO.lift(() => {
            using TextLog log = new();
            MeshCheckParameters counts = MeshCheckParameters.Defaults();
            mesh.Check(log, ref counts);
            return (Logs: Conversions.Present(log.ToString()).ToSeq(), Counts: counts);
        })
           from manifold in MeshManifold.Of(mesh)
           let counts = checkedMesh.Counts
           let edges = new Lazy<ILookup<int, int>>(() => Enumerable.Range(0, mesh.TopologyEdges.Count).ToLookup(edge => mesh.TopologyEdges.GetConnectedFaces(edge).Length))
           select (checkedMesh.Logs, Located<T, Mesh>([
            (DefectKind.Invalid, invalid, static () => [], []),
            (DefectKind.ZeroAreaFaces, counts.DegenerateFaceCount, () => {
                mesh.Faces.GetZeroAreaFaces(out int[] whole, out int[] partial);
                return Components(ComponentIndexType.MeshFace, toSeq(whole) + toSeq(partial));
            }, [Step.Count<Mesh>(static held => {
                int repaired = 0;
                return held.Faces.RemoveZeroAreaFaces(ref repaired) + repaired;
            }, static count => count >= 0)]),
            (DefectKind.NakedEdges, counts.NakedEdgeCount, () => Components(ComponentIndexType.MeshTopologyEdge, toSeq(edges.Value[1])), [Step.Of<Mesh>(static held => held.FillHoles())]),
            (DefectKind.NonManifoldEdges, counts.NonManifoldEdgeCount, () => Components(ComponentIndexType.MeshTopologyEdge, toSeq(edges.Value.Where(static shared => shared.Key > 2).SelectMany(static shared => shared).Order())), []),
            (DefectKind.ShortEdges, counts.ExtremelyShortEdgeCount, static () => [], [Step.Count<Mesh>(held => held.CollapseFacesByEdgeLength(bGreaterThan: false, tolerances.Absolute), static count => count >= 0)]),
            (DefectKind.BadNormals, counts.NonUnitVectorNormalCount + counts.ZeroLengthNormalCount + counts.VertexFaceNormalsDifferCount, static () => [],
                [Step.Of<Mesh>(static held => held.FaceNormals.ComputeFaceNormals()), Step.Of<Mesh>(static held => held.Normals.ComputeNormals())]),
            (DefectKind.DuplicateFaces, counts.DuplicateFaceCount, () => Components(ComponentIndexType.MeshFace, toSeq(mesh.Faces.GetDuplicateFaces())), [Step.Of<Mesh>(static held => {
                using Mesh? removed = held.Faces.ExtractDuplicateFaces();
                return removed is not null;
            })]),
            (DefectKind.RandomNormals, counts.RandomFaceNormalCount, static () => [], [Step.Count<Mesh>(static held => held.UnifyNormals(), static count => count >= 0)]),
            (DefectKind.DisjointPieces, counts.DisjointMeshCount > 1 ? counts.DisjointMeshCount : 0, static () => [], []),
            (DefectKind.UnusedVertices, counts.UnusedVertexCount, static () => [], [Step.Count<Mesh>(static held => held.Vertices.CullUnused(), static count => count >= 0)]),
            (DefectKind.SelfIntersections, counts.SelfIntersectingPairsCount,
                () => Components(ComponentIndexType.MeshFace, toSeq(mesh.Faces.GetClashingFacePairs(counts.SelfIntersectingPairsCount)).Bind(static pair => Seq(pair.I, pair.J)).Distinct()), []),
            (DefectKind.InvalidNgons, counts.InvalidNgonCount, () => Components(ComponentIndexType.MeshNgon, Ngons(mesh)),
                [Step.Of<Mesh>(static held => {
                    Seq<int> broken = Ngons(held);
                    return held.Ngons.RemoveNgons(broken) == broken.Count;
                })]),
            (DefectKind.InwardSolid, manifold is MeshManifold.Solid { Outward: false } ? 1 : 0, static () => [], [Step.Then<Mesh>(static held => {
                Mesh rebuilt = new();
                rebuilt.Append(held);
                rebuilt.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true);
                return rebuilt;
            })]),
        ]));

    private static Seq<int> Ngons(Mesh mesh) => toSeq(Range(0, mesh.Ngons.Count)).Filter(ngon => mesh.Ngons.IsValid(ngon) is 0u).Strict();

    // --- [BREPS]

    private static (Seq<string> Logs, Seq<Defect<T>> Defects) BrepDefects<T>(Tolerances tolerances, Brep brep, int invalid) where T : GeometryBase {
        ILookup<EdgeAdjacency, int> edges = brep.Edges.ToLookup(static edge => edge.Valence, static edge => edge.EdgeIndex);
        return (
            Seq(brep.IsValidTopology(out string topology) ? None : Conversions.Present(topology), brep.IsValidGeometry(out string shape) ? None : Conversions.Present(shape), brep.IsValidTolerancesAndFlags(out string flags) ? None : Conversions.Present(flags)).Somes(),
            Located<T, Brep>([
                (DefectKind.Invalid, invalid, static () => [], [Step.Of<Brep>(held => held.Repair(tolerances.Absolute))]),
                (DefectKind.NakedEdges, edges[EdgeAdjacency.Naked].Count(), () => Components(ComponentIndexType.BrepEdge, toSeq(edges[EdgeAdjacency.Naked])),
                    [Step.Count<Brep>(held => held.JoinNakedEdges(tolerances.Absolute), static count => count >= 0)]),
                (DefectKind.NonManifoldEdges, edges[EdgeAdjacency.NonManifold].Count(), () => Components(ComponentIndexType.BrepEdge, toSeq(edges[EdgeAdjacency.NonManifold])), []),
                (DefectKind.InwardSolid, brep.SolidOrientation is BrepSolidOrientation.Inward ? 1 : 0, static () => [], [Step.Of<Brep>(static held => {
                    held.Flip();
                    return true;
                })]),
            ]));
    }

    // --- [CURVES]

    private static Seq<Defect<T>> CurveDefects<T>(Tolerances tolerances, Curve curve, int invalid) where T : GeometryBase
        => Located<T, Curve>([
            (DefectKind.Invalid, invalid, static () => [], [Step.Of<Curve>(held => held.Repair(tolerances.Absolute))]),
            (DefectKind.ShortCurve, curve.IsShort(tolerances.Absolute) ? 1 : 0, static () => [], []),
            (DefectKind.OpenCurve, !curve.IsClosed && curve.IsClosable(tolerances.Absolute) ? 1 : 0, static () => [], [Step.Of<Curve>(held => held.MakeClosed(tolerances.Absolute))]),
            (DefectKind.SeamKink, curve.IsClosed && curve.TangentAtStart * curve.TangentAtEnd < Math.Cos(tolerances.Angle) ? 1 : 0, static () => [], []),
        ]);

    // --- [STEPS]

    private static Seq<Defect<T>> Located<T, TKind>(Seq<(DefectKind Kind, int Count, Func<Seq<ComponentIndex>> At, Seq<Step<TKind>> Repair)> rows) where T : GeometryBase where TKind : GeometryBase
        => rows.Filter(static row => row.Count > 0).Map(static row => new Defect<T>(row.Kind, row.Count, row.At(), row.Repair.Map(Lifted<T, TKind>))).Strict();

    private static Step<T> Lifted<T, TKind>(Step<TKind> step) where T : GeometryBase where TKind : GeometryBase
        => new(target => step.Run((TKind)(GeometryBase)target).Map(static result => (T)(GeometryBase)result), step.Subject);

    private static Seq<ComponentIndex> Components(ComponentIndexType kind, Seq<int> indices) => indices.Map(index => new ComponentIndex(kind, index)).Strict();
}
