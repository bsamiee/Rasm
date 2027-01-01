using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Units;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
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

public sealed record Defect(DefectKind Kind, int Count, Seq<ComponentIndex> At, Seq<GeometryEdit> Repair) {
    public Option<double> Gap { get; init; }
}

public sealed record Diagnosis(Option<string> Log, Seq<Defect> Defects) {
    private static readonly Seq<(DefectKind Kind, Func<BrepEdge, double, bool> Matches, Seq<GeometryEdit> Repair)> s_edges = [
        (DefectKind.NakedEdges, static (edge, _) => edge.Valence is EdgeAdjacency.Naked, [BrepEdit.JoinNakedEdges]),
        (DefectKind.NonManifoldEdges, static (edge, _) => edge.Valence is EdgeAdjacency.NonManifold, []),
        (DefectKind.ShortEdges, static (edge, tolerance) => edge.IsShort(tolerance), [BrepEdit.RemoveMicroEdges]),
        (DefectKind.LooseEdges, static (edge, tolerance) => edge.Tolerance > tolerance, []),
    ];

    public EditSequence Repair => new(Defects.Bind(static defect => defect.Repair).Strict());

    public static IO<Diagnosis> Of(Conditions conditions, GeometryBase geometry)
        => Operations.Detached(Seq(geometry), held => IO.lift(() => {
            GeometryBase subject = held[0];
            double tolerance = conditions.Tolerances.Absolute;
            bool valid = subject.IsValidWithLog(out string log);
            (Seq<string> Logs, Seq<Defect> Rows) family = subject switch {
                Mesh mesh => Meshed(mesh, tolerance),
                Brep brep when valid => ([], Edges(brep, tolerance)),
                Curve curve => ([], Seq(
                    Conversions.Present(curve.IsShort(tolerance), new Defect(DefectKind.ShortCurve, 1, [], [])),
                    curve.IsClosed
                        ? Conversions.Present(!curve.IsContinuous(Continuity.G1_locus_continuous, curve.Domain.T1), new Defect(DefectKind.SeamKink, 1, [], []))
                        : Conversions.Present(curve.IsClosable(tolerance), new Defect(DefectKind.OpenCurve, 1, [], [new GeometryEdit.Close()]))).Somes().Strict()),
                _ => ([], []),
            };
            return new Diagnosis(Conversions.Present(string.Join(Environment.NewLine, Conversions.Present(log).ToSeq() + family.Logs)),
                valid ? family.Rows : new Defect(DefectKind.Invalid, 1, [], subject is Mesh or Brep or Curve ? [new GeometryEdit.Repair()] : []).Cons(family.Rows));
        }));

    private static Seq<Defect> Edges(Brep brep, double tolerance)
        => s_edges.Choose(rule => {
            Seq<BrepEdge> edges = toSeq(brep.Edges).Filter(edge => rule.Matches(edge, tolerance)).Strict();
            return edges.IsEmpty ? None : Some(new Defect(rule.Kind, edges.Count, Components(ComponentIndexType.BrepEdge, edges.Map(static edge => edge.EdgeIndex)), rule.Repair) {
                Gap = rule.Kind == DefectKind.NakedEdges && edges.Count > 1 ? Gap(edges) : None,
            });
        }).Strict() + (brep.SolidOrientation is BrepSolidOrientation.Inward ? Seq(new Defect(DefectKind.InwardSolid, 1, [], [new GeometryEdit.Flip()])) : []);

    private static (Seq<string> Logs, Seq<Defect> Rows) Meshed(Mesh mesh, double tolerance) {
        using TextLog log = new();
        MeshCheckParameters counts = MeshCheckParameters.Defaults();
        _ = mesh.Check(log, ref counts);
        Seq<(int Edge, int Faces)> edges = counts.NakedEdgeCount + counts.NonManifoldEdgeCount > 0
            ? toSeq(ParallelEnumerable.Range(0, mesh.TopologyEdges.Count).AsOrdered()
                .Select(edge => (Edge: edge, Faces: mesh.TopologyEdges.GetConnectedFaces(edge).Length)).Where(static edge => edge.Faces is 1 or > 2)).Strict()
            : [];
        return (Conversions.Present(log.ToString()).ToSeq(), Seq(
            Found(DefectKind.ZeroAreaFaces, counts.DegenerateFaceCount, static () => [MeshEdit.CullZeroAreaFaces],
                () => mesh.Faces.GetZeroAreaFaces(out int[] whole, out int[] partial) ? Components(ComponentIndexType.MeshFace, Conversions.Rows(whole) + Conversions.Rows(partial)) : []),
            Found(DefectKind.DuplicateFaces, counts.DuplicateFaceCount, static () => [MeshEdit.CullDuplicateFaces],
                () => Components(ComponentIndexType.MeshFace, Conversions.Rows(mesh.Faces.GetDuplicateFaces()))),
            Found(DefectKind.NonManifoldEdges, counts.NonManifoldEdgeCount, static () => [MeshEdit.CullHangingFaces],
                () => Components(ComponentIndexType.MeshTopologyEdge, edges.Filter(static edge => edge.Faces >= 3).Map(static edge => edge.Edge))),
            Found(DefectKind.ShortEdges, counts.ExtremelyShortEdgeCount, () => [new MeshEdit.CollapseFaces { EdgesBelow = tolerance }]),
            Found(DefectKind.NakedEdges, counts.NakedEdgeCount, () => [new MeshEdit.Align(tolerance) { OnlyNaked = true }, new GeometryEdit.FillHoles()],
                () => Components(ComponentIndexType.MeshTopologyEdge, edges.Filter(static edge => edge.Faces is 1).Map(static edge => edge.Edge))),
            Found(DefectKind.DisjointPieces, counts.DisjointMeshCount > 1 ? counts.DisjointMeshCount : 0),
            Found(DefectKind.SelfIntersections, counts.SelfIntersectingPairsCount, at: () => Components(ComponentIndexType.MeshFace,
                Conversions.Rows(mesh.Faces.GetClashingFacePairs(counts.SelfIntersectingPairsCount)).Bind(static pair => Seq(pair.I, pair.J)).Distinct())),
            Found(DefectKind.InvalidNgons, counts.InvalidNgonCount, static () => [new MeshEdit.RemoveNgons { InvalidOnly = true }],
                () => Components(ComponentIndexType.MeshNgon, toSeq(Range(0, mesh.Ngons.Count)).Filter(ngon => mesh.Ngons.IsValid(ngon) is 0u))),
            Found(DefectKind.UnusedVertices, counts.UnusedVertexCount, static () => [MeshEdit.CullUnusedVertices],
                () => Components(ComponentIndexType.MeshVertex, toSeq(Range(0, mesh.Vertices.Count)).Filter(index => mesh.Vertices.GetVertexFaces(index) is null or []))),
            Found(DefectKind.RandomNormals, counts.RandomFaceNormalCount, static () => [MeshEdit.UnifyNormals, MeshEdit.FaceOutward]),
            Found(DefectKind.InwardSolid, mesh.SolidOrientation() < 0 ? 1 : 0, static () => [MeshEdit.FaceOutward]),
            Found(DefectKind.BadNormals, counts.NonUnitVectorNormalCount + counts.ZeroLengthNormalCount + counts.VertexFaceNormalsDifferCount, static () => [MeshEdit.ComputeNormals])
        ).Somes().Strict());

        static Option<Defect> Found(DefectKind kind, int count, Func<Seq<GeometryEdit>>? repair = null, Func<Seq<ComponentIndex>>? at = null)
            => count > 0 ? Some(new Defect(kind, count, at?.Invoke() ?? [], repair?.Invoke() ?? [])) : None;
    }

    private static Option<double> Gap(Seq<BrepEdge> open) {
        return open.Traverse(edge => Across(edge)).As().Map(static distances => distances.Max(0d));

        Option<double> Across(BrepEdge edge) {
            Point3d middle = edge.PointAtMid;
            return open.Fold(Option<double>.None, (best, other) =>
                !ReferenceEquals(other, edge) && best != Some(0d) && other.ClosestPoint(middle, out double at, best.IfNone(0d))
                    ? Some(other.PointAt(at).DistanceTo(middle)) : best);
        }
    }

    internal static Seq<Finding> Located(double tolerance, Seq<Brep> breps, params Seq<DefectKind> kinds)
        => Finding.Locations(kinds.Choose(kind => s_edges.Find(rule => rule.Kind == kind))
            .Map(rule => (rule.Kind, breps.Bind(brep => toSeq(brep.Edges).Filter(edge => rule.Matches(edge, tolerance))).Map(static edge => edge.PointAtMid).Strict())).Strict());

    private static Seq<ComponentIndex> Components(ComponentIndexType kind, Seq<int> indices) => indices.Map(index => new ComponentIndex(kind, index)).Strict();
}
