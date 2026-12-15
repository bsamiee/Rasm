using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum MeshVertexSpace { Vertex = 0, TopologyVertex = 1 }

// --- [MODELS] --------------------------------------------------------------------------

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

    public static Fin<MeshField> Validated(Mesh mesh, MeshVertexSpace space, Seq<double> values)
        => Fin.Succ(space switch { MeshVertexSpace.Vertex => mesh.Vertices.Count, _ => mesh.TopologyVertices.Count })
            .Bind(count => (
                    Fault.Unless(values.Count == count, RhinoReason.Mismatched, (values.Count, count)),
                    Products.Each(values, static (value, index) => Fault.Unless(double.IsFinite(value), RhinoReason.OutOfRange, value, index)))
                .Apply((_, _) => new MeshField(space, values.Strict(), None))
                .As());

    public static unsafe IO<MeshField> Of(Mesh mesh, MeshFieldKind kind)
        => use(static () => new SimpleArrayDouble()).Bind(values => Products.OnGeometry([mesh], IO.lift(() => Native.Value<double>(kind, total =>
                ModelingNative.rasm_rhino_mesh_field_read((void*)Interop.NativeGeometryConstPointer(mesh), (rasm_rhino_mesh_field)kind.Key, (void*)values.NonConstPointer(), total), mesh, values)
            .Map(total => new MeshField(kind.Space, toSeq(values.ToArray()), Conversions.Present(kind == MeshFieldKind.Gaussian, total))))))
            .Bracket();

    public unsafe IO<MeshField> Laplacian(Mesh mesh)
        => Space switch {
            MeshVertexSpace.TopologyVertex => use(static () => new SimpleArrayDouble()).Bind(output => Products.OnGeometry([mesh], IO.lift(() => Native.Value<byte>(Space, _ => {
                fixed (double* input = Values.AsSpan()) {
                    return ModelingNative.rasm_rhino_mesh_laplacian_read((void*)Interop.NativeGeometryConstPointer(mesh), input, (nuint)Values.Count, (void*)output.NonConstPointer());
                }
            }, mesh, output)
                .Map(_ => new MeshField(MeshVertexSpace.TopologyVertex, toSeq(output.ToArray()), None)))))
                .Bracket(),
            _ => IO.fail<MeshField>(Fault.Of(RhinoReason.Mismatched, Space)),
        };

    // --- [LEVELS]

    public IO<Seq<(double Level, Seq<Curve> Curves)>> Levels(Tolerances tolerances, Mesh mesh, Seq<double> levels)
        => from valid in IO.lift(() => Validated(mesh, Space, Values))
           from finite in IO.lift(() => Products.Each(levels, static (level, index) => Fault.Unless(double.IsFinite(level), RhinoReason.OutOfRange, level, index)))
           let stations = toSeq(mesh.Vertices.ToPoint3dArray()).Map((at, vertex) => new Station(at, Space switch {
               MeshVertexSpace.Vertex => Values[vertex],
               _ => Values[mesh.TopologyVertices.TopologyVertexIndex(vertex)],
           })).Strict()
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
            .SelectMany(static meeting => Seq(KeyValuePair.Create(meeting[0], meeting[1]), KeyValuePair.Create(meeting[1], meeting[0]))).ToFrozenDictionary();
        return toSeq(Enumerable.Range(0, ends.Length).OrderBy(onward.ContainsKey))
            .Fold((Walked: LanguageExt.HashSet<int>(), Trails: Seq<Seq<int>>()), (held, start) => held.Walked.Contains(start / 2) ? held : Walked(held, Trail(onward, start))).Trails
            .Map(trail => trail.Add(trail[^1] ^ 1).Map(end => ends[end]).Strict()).Strict();
    }

    private static (LanguageExt.HashSet<int> Walked, Seq<Seq<int>> Trails) Walked((LanguageExt.HashSet<int> Walked, Seq<Seq<int>> Trails) held, Seq<int> trail)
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

public closed record MeshManifold {
    public static IO<MeshManifold> Of(Mesh mesh)
        => IO.lift(MeshManifold () => (Manifold: mesh.IsManifold(topologicalTest: true, out bool isOriented, out bool hasBoundary), Boundary: hasBoundary) switch {
            (Manifold: false, _) => new NonManifold(),
            (_, Boundary: true) => new Open(isOriented),
            _ when mesh.SolidOrientation() is not 0 and var orientation => new Solid(Outward: orientation > 0),
            _ => new Closed(),
        });

    public sealed record NonManifold : MeshManifold;

    public sealed record Open(bool IsOriented) : MeshManifold;

    public sealed record Closed : MeshManifold;

    public sealed record Solid(bool Outward) : MeshManifold;
}
