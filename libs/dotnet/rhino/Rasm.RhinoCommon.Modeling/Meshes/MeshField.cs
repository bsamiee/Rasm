using System.Collections.Generic;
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
    public static readonly MeshFieldKind Voronoi = new((int)rhino_mesh_field.voronoi, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind TopologyVoronoi = new((int)rhino_mesh_field.topology_voronoi, MeshVertexSpace.TopologyVertex);
    public static readonly MeshFieldKind Gaussian = new((int)rhino_mesh_field.gaussian, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind BoundaryGaussian = new((int)rhino_mesh_field.gaussian_boundary, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind DihedralMean = new((int)rhino_mesh_field.dihedral_mean, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind BoundaryDihedralMean = new((int)rhino_mesh_field.dihedral_mean_boundary, MeshVertexSpace.Vertex);
    public static readonly MeshFieldKind LaplacianMean = new((int)rhino_mesh_field.laplacian_mean, MeshVertexSpace.Vertex);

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
        => (Counted(mesh, space, values.Count), Finite(values))
            .Apply((_, _) => new MeshField(space, values.Strict(), None)).As();

    private static Fin<Unit> Counted(Mesh mesh, MeshVertexSpace space, int count) {
        int expected = space.Count(mesh);
        return Fault.Unless(count == expected, RhinoReason.Mismatched, (count, expected));
    }

    private static Fin<Unit> Finite(Seq<double> values)
        => toSeq(values.Index().Where(static row => !double.IsFinite(row.Item))).Strict() switch {
            [] => unit,
            var invalid => Error.Many(invalid.Map<Error>(static row => Fault.Of(RhinoReason.OutOfRange, row.Item, row.Index))),
        };

    public static unsafe IO<MeshField> Of(Mesh mesh, MeshFieldKind kind)
        => Read(mesh, kind, kind.Space, (source, output) => total =>
                ModelingNative.rhino_mesh_field_read((void*)source, (rhino_mesh_field)kind.Key, (void*)output, total))
            .Map(result => new MeshField(kind.Space, result.Values, Conversions.Present(kind == MeshFieldKind.Gaussian, result.Total)));

    public unsafe IO<MeshField> Laplacian(Mesh mesh)
        => from valid in IO.lift(Fault.Unless(Space == MeshVertexSpace.TopologyVertex, RhinoReason.Mismatched, Space))
           from result in Read(mesh, Space, Space, (source, output) => _ => {
               fixed (double* input = Values.AsSpan())
                   return ModelingNative.rhino_mesh_laplacian_read((void*)source, input, (nuint)Values.Count, (void*)output);
           }, Some(Values.Count))
           select new MeshField(Space, result.Values, None);

    private static IO<(Seq<double> Values, double Total)> Read(Mesh mesh, object subject, MeshVertexSpace space, Func<nint, nint, NativeEntry<double>> entry,
        Option<int> inputCount = default)
        => Calls.OnGeometry([mesh],
            (from count in IO.lift(() => space.Count(mesh))
             from aligned in IO.lift(Fault.Unless(inputCount.ForAll(size => size == count), RhinoReason.Mismatched, (inputCount, count)))
             from output in use(static () => new SimpleArrayDouble())
             from total in IO.lift(() => Native.Value(subject, entry(Interop.NativeGeometryConstPointer(mesh), output.NonConstPointer()), mesh, output))
             let values = toSeq(output.ToArray())
             from counted in IO.lift(Fault.Unless(values.Count == count, RhinoReason.Mismatched, (values.Count, count)))
             from finite in IO.lift(Finite(values))
             select (values, total)).Bracket());

    // --- [LEVELS]

    public IO<Seq<(double Level, Seq<Curve> Curves)>> Levels(Tolerances tolerances, Mesh mesh, Seq<double> levels)
        => Calls.OnGeometry([mesh],
            from valid in IO.lift(() => Counted(mesh, Space, Values.Count))
            from requested in IO.lift(() => Finite(levels))
            from token in cancelToken
            let contours = Contours(mesh, tolerances, levels, token)
            from curves in Scopes.Transfer(levels.Map(level => Calls.Many<Curve>(() =>
                contours[level].Select(static points => new PolylineCurve(points)), minimum: 0)))
            select levels.Zip(curves, static (level, chains) => (Level: level, Curves: chains)).Strict());

    private ILookup<double, Seq<Point3d>> Contours(Mesh mesh, Tolerances tolerances, Seq<double> levels, CancellationToken token) {
        ImmutableArray<double> cuts = [.. levels.Distinct().Order()];
        (Point3d At, double Value)[] stations = [.. mesh.Vertices.ToPoint3dArray().Select((at, vertex) => (At: at, Value: Values[Space.Index(mesh, vertex)]))];

        int Above(double value) => cuts.BinarySearch(value) switch { >= 0 and var exact => exact + 1, var insertion => ~insertion };

        static Point3d Crossing((Point3d At, double Value) low, (Point3d At, double Value) high, double level)
            => level == high.Value ? high.At : new Line(low.At, high.At).PointAt((level - low.Value) / (high.Value - low.Value));

        IEnumerable<(double Level, Point3d From, Point3d To)> Crossings((Point3d At, double Value) a, (Point3d At, double Value) b, (Point3d At, double Value) c) {
            token.ThrowIfCancellationRequested();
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
