using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MeshVertexSpace {
    public static readonly MeshVertexSpace Vertex = new(static mesh => mesh.Vertices.Count, static (_, vertex) => vertex);
    public static readonly MeshVertexSpace TopologyVertex = new(static mesh => mesh.TopologyVertices.Count, static (mesh, vertex) => mesh.TopologyVertices.TopologyVertexIndex(vertex));

    [UseDelegateFromConstructor]
    public partial int Count(Mesh mesh);

    [UseDelegateFromConstructor]
    public partial int Index(Mesh mesh, int vertex);
}

[SmartEnum<int>]
public sealed partial class MeshFieldKind {
    public static readonly MeshFieldKind Voronoi = new((int)rasm_rhino_mesh_field.voronoi, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind TopologyVoronoi = new((int)rasm_rhino_mesh_field.topology_voronoi, MeshVertexSpace.TopologyVertex);
    public static readonly MeshFieldKind Gaussian = new((int)rasm_rhino_mesh_field.gaussian, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind BoundaryGaussian = new((int)rasm_rhino_mesh_field.gaussian_boundary, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind DihedralMean = new((int)rasm_rhino_mesh_field.dihedral_mean, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind BoundaryDihedralMean = new((int)rasm_rhino_mesh_field.dihedral_mean_boundary, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind LaplacianMean = new((int)rasm_rhino_mesh_field.laplacian_mean, MeshVertexSpace.Vertex);

    public MeshVertexSpace Space { get; }
}

public sealed record MeshField {
    private MeshField(MeshVertexSpace space, Seq<double> values, Option<double> totalAngleDefect) => (Space, Values, TotalAngleDefect) = (space, values, totalAngleDefect);

    // --- [VALUES]

    public MeshVertexSpace Space { get; }

    public Seq<double> Values { get; }

    public Option<double> TotalAngleDefect { get; }

    // --- [READS]

    [MethodShape]
    public static Fin<MeshField> Validated(Mesh mesh, MeshVertexSpace space, Seq<double> values)
        => (Fault.Unless(values.Count == space.Count(mesh), RhinoReason.Mismatched, (values.Count, space.Count(mesh))),
                Products.Each(values, static (value, index) => Fault.Unless(double.IsFinite(value), RhinoReason.OutOfRange, value, index)))
            .Apply((_, _) => new MeshField(space, values.Strict(), None))
            .As();

    public static unsafe IO<MeshField> Of(Mesh mesh, MeshFieldKind kind)
        => Read(mesh, kind, kind.Space, kind == MeshFieldKind.Gaussian, (source, output) => total =>
            ModelingNative.rasm_rhino_mesh_field_read((void*)source, (rasm_rhino_mesh_field)kind.Key, (void*)output, total));

    public unsafe IO<MeshField> Laplacian(Mesh mesh)
        => IO.lift(() => Fault.Unless(Space == MeshVertexSpace.TopologyVertex, RhinoReason.Mismatched, Space))
            .Bind(_ => Read(mesh, Space, MeshVertexSpace.TopologyVertex, totalAngleDefect: false, (source, output) => _ => {
                fixed (double* input = Values.AsSpan())
                    return ModelingNative.rasm_rhino_mesh_laplacian_read((void*)source, input, (nuint)Values.Count, (void*)output);
            }));

    private static IO<MeshField> Read(Mesh mesh, object subject, MeshVertexSpace space, bool totalAngleDefect, Func<nint, nint, NativeEntry<double>> entry)
        => use(static () => new SimpleArrayDouble()).Bind(output => Products.OnGeometry([mesh], IO.lift(() =>
                Native.Value(subject, entry(Interop.NativeGeometryConstPointer(mesh), output.NonConstPointer()), mesh, output)
                    .Map(total => new MeshField(space, toSeq(output.ToArray()), Conversions.Present(totalAngleDefect, total))))))
            .Bracket();

    // --- [LEVELS]

    public IO<Seq<(double Level, Seq<Curve> Curves)>> Levels(Tolerances tolerances, Mesh mesh, Seq<double> levels)
        => from valid in IO.lift(() => Validated(mesh, Space, Values))
           from finite in IO.lift(() => Products.Each(levels, static (level, index) => Fault.Unless(double.IsFinite(level), RhinoReason.OutOfRange, level, index)))
           let stations = toSeq(mesh.Vertices.ToPoint3dArray()).Map((at, vertex) => new Station(at, Values[Space.Index(mesh, vertex)])).Strict()
           let triangles = toSeq(mesh.Faces.SelectMany(static face => face.IsQuad ? Seq((face.A, face.B, face.C), (face.A, B: face.C, C: face.D)) : Seq((face.A, face.B, face.C))))
               .Map(corner => new Triangle(stations[corner.A], stations[corner.B], stations[corner.C]))
               .Strict()
           from curves in Products.Transfer(levels.Map(level =>
               Products.Many<Curve>(() => Chained(Crossings(tolerances, triangles, level)).Map(static points => new PolylineCurve(points)), required: false)))
           select levels.Zip(curves, static (level, chains) => (Level: level, Curves: chains)).Strict();

    private static Seq<(Point3d From, Point3d To)> Crossings(Tolerances tolerances, Seq<Triangle> triangles, double level)
        => triangles
            .Filter(triangle => triangle.Least < level && triangle.Most >= level)
            .Map(triangle => Seq((From: triangle.A, To: triangle.B), (From: triangle.B, To: triangle.C), (From: triangle.C, To: triangle.A))
                .Filter(side => (side.From.Value < level) != (side.To.Value < level))
                .Map(side => side.From.Value < side.To.Value ? Station.Crossing(side.From, side.To, level) : Station.Crossing(side.To, side.From, level))
                .Strict())
            .Map(static ends => ends[0] < ends[1] ? (From: ends[0], To: ends[1]) : (From: ends[1], To: ends[0]))
            .Filter(segment => segment.From.DistanceTo(segment.To) >= tolerances.Absolute)
            .Distinct()
            .Strict();

    private static Seq<Seq<Point3d>> Chained(Seq<(Point3d From, Point3d To)> segments) {
        ImmutableArray<Point3d> ends = [.. segments.Bind(static segment => Seq(segment.From, segment.To))];
        FrozenDictionary<int, int> onward = Enumerable.Range(0, ends.Length).GroupBy(end => ends[end])
            .Select(static meeting => toSeq(meeting).Strict()).Where(static meeting => meeting.Count is 2)
            .SelectMany(static meeting => Seq((From: meeting[0], To: meeting[1]), (From: meeting[1], To: meeting[0]))).ToFrozenDictionary(static pair => pair.From, static pair => pair.To);
        return toSeq(Enumerable.Range(0, ends.Length).OrderBy(onward.ContainsKey))
            .Fold((Walked: HashSet<int>(), Trails: Seq<Seq<int>>()), (held, start) => held.Walked.Contains(start / 2) ? held : Walked(held, Trail(onward, start))).Trails
            .Map(trail => trail.Add(trail[^1] ^ 1).Map(end => ends[end]).Strict()).Strict();
    }

    private static (HashSet<int> Walked, Seq<Seq<int>> Trails) Walked((HashSet<int> Walked, Seq<Seq<int>> Trails) held, Seq<int> trail)
        => (held.Walked.TryAddRange(trail.Map(static end => end / 2)), held.Trails.Add(trail));

    private static Seq<int> Trail(FrozenDictionary<int, int> onward, int start)
        => toSeq(LanguageExt.List.unfold(Some(start), held => held.Map(end => (end, onward.TryGetValue(end ^ 1, out int next) && next != start ? Some(next) : None)))).Strict();

    private readonly record struct Station(Point3d At, double Value) {
        public static Point3d Crossing(Station below, Station above, double level) => new Line(below.At, above.At).PointAt((level - below.Value) / (above.Value - below.Value));
    }

    private readonly record struct Triangle(Station A, Station B, Station C) {
        public double Least { get; } = double.Min(A.Value, double.Min(B.Value, C.Value));

        public double Most { get; } = double.Max(A.Value, double.Max(B.Value, C.Value));
    }
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record MeshManifold {
    public static IO<MeshManifold> Of(Mesh mesh)
        => IO.lift(MeshManifold () => (Manifold: mesh.IsManifold(topologicalTest: true, out bool isOriented, out bool hasBoundary), Boundary: hasBoundary, Oriented: isOriented) switch {
            (Manifold: false, _, _) => new NonManifold(),
            (_, Boundary: true, Oriented: var oriented) => new Open(oriented),
            (_, _, Oriented: true) => Conversions.SignedVolume(mesh).Filter(static volume => volume is > 0d or < 0d).Map(static MeshManifold (volume) => new Solid(Outward: volume > 0d)).IfNone(static () => new Closed()),
            _ => new Closed(),
        });

    public sealed record NonManifold : MeshManifold;

    public sealed record Open(bool IsOriented) : MeshManifold;

    public sealed record Closed : MeshManifold;

    public sealed record Solid(bool Outward) : MeshManifold;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record MeshSelection {
    public sealed record FaceLoop(int Face, Seq<int> Chosen) : MeshSelection;

    public sealed record EdgeRidge(int Edge, Seq<int> Chosen) : MeshSelection;

    public bool Iterative { get; init; }

    public IO<Seq<int>> Extended(Mesh mesh)
        => Products.OnGeometry([mesh], IO.lift(() => this switch {
            FaceLoop { Face: var face, Chosen: var chosen } =>
                mesh.Within(ComponentIndexType.MeshFace, chosen.Add(face)).Map(_ => Conversions.Rows(mesh.ExtendSelectionByFaceLoop([.. chosen], face, Iterative))),
            EdgeRidge { Edge: var edge, Chosen: var chosen } =>
                mesh.Within(ComponentIndexType.MeshTopologyEdge, chosen.Add(edge)).Map(_ => Conversions.Rows(mesh.ExtendSelectionByEdgeRidge([.. chosen], edge, Iterative))),
        }));
}
