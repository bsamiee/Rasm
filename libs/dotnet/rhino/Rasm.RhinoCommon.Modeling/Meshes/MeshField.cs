using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rhino;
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
    public static readonly MeshFieldKind Voronoi = new((int)rhino_mesh_field.voronoi, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind TopologyVoronoi = new((int)rhino_mesh_field.topology_voronoi, MeshVertexSpace.TopologyVertex);
    public static readonly MeshFieldKind Gaussian = new((int)rhino_mesh_field.gaussian, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind BoundaryGaussian = new((int)rhino_mesh_field.gaussian_boundary, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind DihedralMean = new((int)rhino_mesh_field.dihedral_mean, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind BoundaryDihedralMean = new((int)rhino_mesh_field.dihedral_mean_boundary, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind LaplacianMean = new((int)rhino_mesh_field.laplacian_mean, MeshVertexSpace.Vertex);

    public MeshVertexSpace Space { get; }
}

public sealed record MeshFieldTopology(
    int TopologyVertices,
    int TopologyEdges,
    int Faces,
    int NakedEdges,
    int NonManifoldEdges,
    int NonManifoldVertices,
    int IsolatedVertices,
    int Components,
    int EulerCharacteristic) {
    public bool IsManifold => NonManifoldEdges is 0 && NonManifoldVertices is 0;

    public bool HasBoundary => NakedEdges > 0;

    public bool IsClosedManifold => Faces > 0 && IsManifold && !HasBoundary;

    public bool HasDetachedComponents => Components > 1;

    internal static MeshFieldTopology From(rhino_mesh_topology native)
        => new(
            native.topology_vertices,
            native.topology_edges,
            native.faces,
            native.naked_edges,
            native.non_manifold_edges,
            native.non_manifold_vertices,
            native.isolated_vertices,
            native.components,
            native.euler_characteristic);

    public static MeshFieldTopology Of(Mesh mesh) {
        int vertices = mesh.TopologyVertices.Count;
        int faces = mesh.Faces.Count;
        int[][] adjacent = [.. Enumerable.Range(0, mesh.TopologyEdges.Count).Select(edge => mesh.TopologyEdges.GetConnectedFaces(edge) ?? [])];
        int[] fans = [.. Enumerable.Range(0, vertices).Select(vertex => {
            int[][] incident = [.. (mesh.TopologyVertices.ConnectedEdges(vertex) ?? [])
                .Where(edge => edge >= 0 && edge < adjacent.Length).Select(edge => adjacent[edge])];
            return CountComponents(incident, incident.SelectMany(static attached => attached).Distinct());
        })];
        int naked = adjacent.Count(static attached => attached.Length is 1);
        int nonManifold = adjacent.Count(static attached => attached.Length > 2);
        int isolated = fans.Count(static fan => fan is 0);
        int activeEdges = adjacent.Count(static attached => attached.Length > 0);
        return new(vertices, adjacent.Length, faces, naked, nonManifold, fans.Count(static fan => fan > 1), isolated,
            CountComponents(adjacent, Enumerable.Range(0, faces)), vertices - isolated - activeEdges + faces);
    }

    private static int CountComponents(int[][] edges, IEnumerable<int> faces)
        => TopologyGraph.Partition(faces, edges.SelectMany(static attached => attached.Skip(1).Select(face => (attached[0], face)))).SetCount;
}

public sealed record MeshContours(Seq<(double Level, Seq<Curve> Curves)> Cuts) : Shapes {
    public override Seq<GeometryBase> Geometry => [.. Cuts.Bind(static cut => cut.Curves)];
}

public sealed record MeshField {
    private readonly Seq<int> _corners;
    private readonly Seq<int> _topologyVertices;

    private MeshField(Mesh mesh, MeshVertexSpace space, Seq<double> values, MeshFieldTopology topology, Option<double> totalAngleDefect = default) {
        (Space, Values, Topology, TotalAngleDefect) = (space, values.Strict(), topology, totalAngleDefect);
        _corners = toSeq(mesh.Faces.ToIntArray(asTriangles: false));
        _topologyVertices = toSeq(Enumerable.Range(0, mesh.Vertices.Count).Select(mesh.TopologyVertices.TopologyVertexIndex)).Strict();
    }

    // --- [VALUES]

    public MeshVertexSpace Space { get; }

    public Seq<double> Values { get; private init; }

    public Seq<Option<double>> Samples => Values.Map(static value => RhinoMath.IsValidDouble(value) ? Some(value) : None).Strict();

    public Seq<int> Invalid => toSeq(Values.Index().Where(static row => !RhinoMath.IsValidDouble(row.Item)).Select(static row => row.Index)).Strict();

    public Option<double> TotalAngleDefect { get; private init; }

    public MeshFieldTopology Topology { get; }

    // --- [READS]

    [MethodShape]
    public static Fin<MeshField> Validated(Mesh mesh, MeshVertexSpace space, Seq<double> values)
        => Validated(mesh, space, values, static _ => true);

    public static Fin<MeshField> Validated(Mesh mesh, MeshVertexSpace space, Seq<Option<double>> samples)
        => Validated(mesh, space, samples.Map(static sample => sample.IfNone(double.NaN)).Strict(), index => samples[index].IsSome);

    private static Fin<MeshField> Validated(Mesh mesh, MeshVertexSpace space, Seq<double> values, Func<int, bool> present) {
        int expected = space.Count(mesh);
        return (Fault.Unless(values.Count == expected, RhinoReason.Mismatched, (values.Count, expected)), Finite(values, present))
            .Apply((_, _) => new MeshField(mesh, space, values, MeshFieldTopology.Of(mesh))).As();
    }

    private Fin<Unit> Corresponds(Mesh mesh)
        => Fault.Unless(mesh.Vertices.Count == _topologyVertices.Count && mesh.Faces.Count == Topology.Faces && Space.Count(mesh) == Values.Count
            && _corners.AsSpan().SequenceEqual(mesh.Faces.ToIntArray(asTriangles: false))
            && Enumerable.Range(0, mesh.Vertices.Count).Select(mesh.TopologyVertices.TopologyVertexIndex).SequenceEqual(_topologyVertices),
            RhinoReason.Mismatched, (Space, Values.Count, Topology));

    private static Fin<Unit> Finite(Seq<double> values, Func<int, bool>? present = null)
        => toSeq(values.Index().Where(row => !RhinoMath.IsValidDouble(row.Item) && present?.Invoke(row.Index) is not false)).Strict() switch {
            [] => unit,
            var invalid => Error.Many(invalid.Map<Error>(static row => Fault.Of(RhinoReason.OutOfRange, row.Item, row.Index))),
        };

    public static unsafe IO<MeshField> Of(Mesh mesh, MeshFieldKind kind)
        => Calls.OnGeometry([mesh],
            (from count in IO.lift(() => kind.Space.Count(mesh))
             from output in use(static () => new SimpleArrayDouble())
             from topology in IO.lift(() => Native.Value<rhino_mesh_topology>(kind,
                 diagnosed => ModelingNative.rhino_mesh_field_read_diagnosed(
                     (void*)Interop.NativeGeometryConstPointer(mesh), (rhino_mesh_field)kind.Key, (void*)output.NonConstPointer(), diagnosed),
                 mesh, output))
             let values = toSeq(output.ToArray())
             from counted in IO.lift(Fault.Unless(values.Count == count, RhinoReason.Mismatched, (values.Count, count)))
             select new MeshField(mesh, kind.Space, values, MeshFieldTopology.From(topology),
                 Conversions.Present(topology.has_total_angle_defect && RhinoMath.IsValidDouble(topology.total_angle_defect), topology.total_angle_defect))).Bracket());

    public unsafe IO<MeshField> Laplacian(Mesh mesh)
        => Calls.OnGeometry([mesh],
            (from valid in IO.lift(Fault.Unless(Space == MeshVertexSpace.TopologyVertex, RhinoReason.Mismatched, Space))
             from finite in IO.lift(Finite(Values))
             from aligned in IO.lift(() => Corresponds(mesh))
             from output in use(static () => new SimpleArrayDouble())
             from computed in IO.lift(() => Native.Value<byte>(Space, _ => {
                 fixed (double* input = Values.AsSpan())
                     return ModelingNative.rhino_mesh_laplacian_read((void*)Interop.NativeGeometryConstPointer(mesh), input, (nuint)Values.Count, (void*)output.NonConstPointer());
             }, mesh, output))
             let values = toSeq(output.ToArray()).Map(static value => RhinoMath.IsValidDouble(value) ? value : double.NaN).Strict()
             from counted in IO.lift(Fault.Unless(values.Count == Values.Count, RhinoReason.Mismatched, (values.Count, Values.Count)))
             select this with { Values = values, TotalAngleDefect = None }).Bracket());

    // --- [LEVELS]

    public IO<MeshContours> Levels(Tolerances tolerances, Mesh mesh, Seq<double> levels)
        => Calls.OnGeometry([mesh],
            from valid in IO.lift(() => Corresponds(mesh))
            from requested in IO.lift(() => Finite(levels))
            from token in cancelToken
            let contours = Contours(mesh, tolerances, levels, token)
            from curves in Scopes.Transfer(levels.Map(level => Calls.Many<Curve>(() =>
                contours[level].Select(static points => new PolylineCurve(points)), minimum: 0)))
            select new MeshContours(levels.Zip(curves, static (level, chains) => (Level: level, Curves: chains)).Strict()));

    private ILookup<double, Seq<Point3d>> Contours(Mesh mesh, Tolerances tolerances, Seq<double> levels, CancellationToken token) {
        ImmutableArray<double> cuts = [.. levels.Distinct().Order()];
        Seq<double> values = Space == MeshVertexSpace.Vertex ? Values : _topologyVertices.Map(vertex => Values[vertex]);
        (Point3d At, double Value)[] stations = [.. mesh.Vertices.ToPoint3dArray().Zip(values, static (at, value) => (at, value))];

        int Above(double value) => cuts.BinarySearch(value) switch { >= 0 and var exact => exact + 1, var insertion => ~insertion };

        static Point3d Crossing((Point3d At, double Value) low, (Point3d At, double Value) high, double level)
            => level == high.Value ? high.At : new Line(low.At, high.At).PointAt((level - low.Value) / (high.Value - low.Value));

        IEnumerable<(double Level, Point3d From, Point3d To)> Crossings((Point3d At, double Value) a, (Point3d At, double Value) b, (Point3d At, double Value) c) {
            token.ThrowIfCancellationRequested();
            if (!RhinoMath.IsValidDouble(a.Value) || !RhinoMath.IsValidDouble(b.Value) || !RhinoMath.IsValidDouble(c.Value))
                return [];
            ((Point3d At, double Value) low, (Point3d At, double Value) high) = a.Value <= b.Value ? (a, b) : (b, a);
            ((Point3d At, double Value) bottom, (Point3d At, double Value) middle, (Point3d At, double Value) top) =
                c.Value < low.Value ? (c, low, high) : c.Value > high.Value ? (low, high, c) : (low, c, high);
            int start = Above(bottom.Value);
            return Enumerable.Range(start, Above(top.Value) - start).Select(index => {
                double level = cuts[index];
                Point3d first = Crossing(bottom, top, level);
                Point3d second = level <= middle.Value ? Crossing(bottom, middle, level) : Crossing(middle, top, level);
                return first < second ? (level, first, second) : (level, second, first);
            });
        }

        return mesh.Faces.SelectMany(face => {
            IEnumerable<(double Level, Point3d From, Point3d To)> first = Crossings(stations[face.A], stations[face.B], stations[face.C]);
            return face.IsQuad ? first.Concat(Crossings(stations[face.A], stations[face.C], stations[face.D])) : first;
        })
            .Where(segment => segment.From.DistanceTo(segment.To) >= tolerances.Absolute)
            .Distinct()
            .GroupBy(static segment => segment.Level)
            .SelectMany(static group => Chained(toSeq(group.Select(static segment => (segment.From, segment.To))))
                .Map(points => (Level: group.Key, Points: points)))
            .ToLookup(static row => row.Level, static row => row.Points);
    }

    private static Seq<Seq<Point3d>> Chained(Seq<(Point3d From, Point3d To)> segments) {
        ImmutableArray<Point3d> ends = [.. segments.Bind(static segment => Seq(segment.From, segment.To))];
        FrozenDictionary<int, int> onward = Enumerable.Range(0, ends.Length).GroupBy(end => ends[end])
            .Select(static meeting => meeting.ToArray()).Where(static meeting => meeting.Length is 2)
            .SelectMany(static meeting => Seq((From: meeting[0], To: meeting[1]), (From: meeting[1], To: meeting[0])))
            .ToFrozenDictionary(static pair => pair.From, static pair => pair.To);

        Option<int> Next(int end, int start) => onward.TryGetValue(end ^ 1, out int next) && next != start ? Some(next) : None;

        (LanguageExt.HashSet<int> Walked, Seq<Seq<Point3d>> Trails) Step((LanguageExt.HashSet<int> Walked, Seq<Seq<Point3d>> Trails) held, int start) {
            Seq<int> trail = toSeq(LanguageExt.List.unfold(Some(start), current => current.Map(end => (end, Next(end, start))))).Strict();
            return (held.Walked.TryAddRange(trail.Map(static end => end / 2)),
                held.Trails.Add(trail.Add(trail[^1] ^ 1).Map(end => ends[end]).Strict()));
        }

        return toSeq(Enumerable.Range(0, ends.Length).OrderBy(onward.ContainsKey))
            .Fold((Walked: HashSet<int>(), Trails: Seq<Seq<Point3d>>()), (held, start) => held.Walked.Contains(start / 2) ? held : Step(held, start)).Trails;
    }
}

public closed record MeshManifold {
    public static IO<MeshManifold> Of(Mesh mesh)
        => Calls.OnGeometry([mesh], IO.lift(MeshManifold () => {
            bool manifold = mesh.IsManifold(topologicalTest: true, out bool oriented, out bool boundary);
            using VolumeMassProperties? mass = manifold && oriented && !boundary
                ? VolumeMassProperties.Compute(mesh, volume: true, firstMoments: false, secondMoments: false, productMoments: false)
                : null;
            return (manifold, boundary, mass?.Volume) switch {
                (false, _, _) => new NonManifold(),
                (_, true, _) => new Open(oriented),
                (_, _, > 0d) => new Solid(Outward: true),
                (_, _, < 0d) => new Solid(Outward: false),
                _ => new Closed(),
            };
        }));

    public sealed record NonManifold : MeshManifold;

    public sealed record Open(bool IsOriented) : MeshManifold;

    public sealed record Closed : MeshManifold;

    public sealed record Solid(bool Outward) : MeshManifold;
}

public closed record MeshSelection {
    public sealed record FaceLoop(int Face, Seq<int> Chosen) : MeshSelection;

    public sealed record EdgeRidge(int Edge, Seq<int> Chosen) : MeshSelection;

    public bool Iterative { get; init; }

    public IO<Seq<int>> Extended(Mesh mesh) {
        Fin<Seq<int>> Extend(ComponentIndexType kind, Seq<int> chosen, int next, Func<int[], int, bool, int[]> grow)
            => mesh.Within(kind, chosen.Add(next)).Map(_ => Conversions.Rows(grow([.. chosen], next, Iterative)));

        return Calls.OnGeometry([mesh], IO.lift(() => this switch {
            FaceLoop loop => Extend(ComponentIndexType.MeshFace, loop.Chosen, loop.Face, mesh.ExtendSelectionByFaceLoop),
            EdgeRidge ridge => Extend(ComponentIndexType.MeshTopologyEdge, ridge.Chosen, ridge.Edge, mesh.ExtendSelectionByEdgeRidge),
        }));
    }
}
