using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Geometry;
using Rasm.Geometry.Meshes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Geometry.Collections;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MeshVertexSpace {
    public static readonly MeshVertexSpace Vertex = new(static mesh => mesh.Vertices.Count, static (_, vertex) => vertex);
    public static readonly MeshVertexSpace TopologyVertex = new(static mesh => mesh.TopologyVertices.Count, static (mesh, vertex) => mesh.TopologyVertices.TopologyVertexIndex(vertex));

    [UseDelegateFromConstructor]
    public partial int Count(Mesh mesh);

    [UseDelegateFromConstructor]
    public partial int Index(Mesh mesh, int vertex);
}

public sealed record MeshField {
    public Mesh Source { get; }

    public MeshVertexSpace Space { get; }

    public Seq<double> Values { get; private init; }

    public Seq<Option<double>> Samples => Values.Map(Conversions.Present).Strict();

    private MeshField(Mesh mesh, MeshVertexSpace space, Seq<double> values) => (Source, Space, Values) = (mesh, space, values.Strict());

    // --- [FIELDS]

    [MethodShape]
    public static Fin<MeshField> Validated(Mesh mesh, MeshVertexSpace space, Seq<double> values)
        => Validated(mesh, space, values, static _ => true);

    public static Fin<MeshField> Validated(Mesh mesh, MeshVertexSpace space, Seq<Option<double>> samples)
        => Validated(mesh, space, samples.Map(static sample => sample.IfNone(double.NaN)).Strict(), index => samples[index].IsSome);

    private static Fin<MeshField> Validated(Mesh mesh, MeshVertexSpace space, Seq<double> values, Func<int, bool> present) {
        int expected = space.Count(mesh);
        return (Fault.Unless(values.Count == expected, RhinoReason.Mismatched, (values.Count, expected)), Finite(values, present))
            .Apply((_, _) => new MeshField(mesh, space, values)).As();
    }

    public static IO<MeshField> Of(Mesh mesh, MeshVertexSpace space, ScalarField field)
        => Operations.Detached(Seq(mesh), held =>
            from token in cancelToken
            from sampled in IO.lift(() => {
                Point3d[] points = held[0].Vertices.ToPoint3dArray();
                MeshTopologyVertexList places = held[0].TopologyVertices;
                double[] values = [.. ParallelEnumerable.Range(0, space.Count(held[0])).AsOrdered().WithCancellation(token)
                    .Select(index => field.Distance(points[space == MeshVertexSpace.Vertex ? index : places.MeshVertexIndices(index)[0]].ToVector3D()))];
                return Validated(mesh, space, toSeq(values));
            })
            select sampled);

    [Description("The area nearest each vertex, in square units of the model. Over all vertices it adds up to the area of the mesh, a quad taken as two triangles")]
    public static IO<MeshField> Areas(Mesh mesh, MeshVertexSpace space)
        => Operations.Detached(Seq(mesh), held =>
            from body in IO.lift(() => Body(held[0]))
            from parts in (from shapes in Scopes.Acquired(MeshShape.Prepared([body]))
                           from read in shapes[0].Areas()
                           select read).Bracket()
            from field in IO.lift(() => Validated(mesh, space, Summed(held[0], space, body.Triangles.Span, parts.Span)))
            select field);

    private static MeshBody Body(Mesh mesh) {
        Point3d middle = mesh.GetBoundingBox(accurate: false).Center;
        return new(mesh.Vertices.ToPoint3dArray().Select(point => point - middle).Select(static at => new Vector3((float)at.X, (float)at.Y, (float)at.Z)).ToArray(),
            MemoryMarshal.Cast<int, uint>(mesh.Faces.ToIntArray(asTriangles: true)).ToArray());
    }

    private static Seq<double> Summed(Mesh mesh, MeshVertexSpace space, ReadOnlySpan<uint> vertices, ReadOnlySpan<Vector3> areas) {
        double[] sums = new double[space.Count(mesh)];
        ReadOnlySpan<float> parts = MemoryMarshal.Cast<Vector3, float>(areas);
        for (int corner = 0; corner < parts.Length; corner++) sums[space.Index(mesh, (int)vertices[corner])] += parts[corner];
        return toSeq(sums);
    }

    public IO<MeshField> Rebound(Mesh target, Seq<int> sources = default, Option<MeshVertexSpace> space = default)
        => Calls.OnGeometry([target], IO.lift(() => {
            Seq<Option<double>> samples = Samples;
            return (sources.IsEmpty ? samples : Calls.Each(sources, (source, index) =>
                samples.At(source).ToFin(Fault.Of(RhinoReason.OutOfRange, source, index))))
                .Bind(rows => Validated(target, space.IfNone(Space), rows));
        }));

    public unsafe IO<MeshField> Laplacian()
        => OnSource((mesh, _) =>
            from valid in IO.lift(Fault.Unless(Space == MeshVertexSpace.TopologyVertex, RhinoReason.Mismatched, Space))
            from finite in IO.lift(Finite(Values))
            from values in IO.lift(() => Native.Rows<double, double>(Space, static value => value, samples => {
                fixed (double* input = Values.AsSpan())
                    return ModelingNative.rhino_mesh_laplacian_read((ON_Geometry*)Interop.NativeGeometryConstPointer(mesh), input, (nuint)Values.Count, *samples);
            }, mesh))
            select this with { Values = values });

    private static Fin<Unit> Finite(Seq<double> values, Func<int, bool>? present = null)
        => toSeq(values.Index().Where(row => !RhinoMath.IsValidDouble(row.Item) && present?.Invoke(row.Index) is not false)).Strict() switch {
            [] => unit,
            var invalid => Error.Many(invalid.Map<Error>(static row => Fault.Of(RhinoReason.OutOfRange, row.Item, row.Index))),
        };

    private IO<T> OnSource<T>(Func<Mesh, CancellationToken, IO<T>> use)
        => IO.lift(() => Fault.Unless(!Source.Disposed, RhinoReason.Unavailable, Space)).Bind(_ => Operations.Detached(Seq(Source), held =>
            from counted in IO.lift(() => Fault.Unless(Space.Count(held[0]) == Values.Count, RhinoReason.Mismatched, (Space, Values.Count)))
            from token in cancelToken
            from result in use(held[0], token)
            select result));

    // --- [SAMPLING]

    public IO<Seq<Option<double>>> Sampled(Seq<Point3d> points, Option<double> within = default)
        => OnSource((mesh, token) =>
            from reach in IO.lift(Closest.Reach(within))
            from samples in IO.lift(() => Calls.Each(points, (point, index) => {
                token.ThrowIfCancellationRequested();
                return Fault.Unless(point.IsValid, RhinoReason.Invalid, point, index).Map(_ => Optional(mesh.ClosestMeshPoint(point, reach)).Bind(Interpolated));
            }))
            select samples);

    private Option<double> Interpolated(MeshPoint point) {
        MeshFace face = point.Mesh.Faces[point.FaceIndex];
        IEnumerable<double> weights = face.IsTriangle ? point.T.Take(3) : point.T;
        return toSeq(weights.Index().Where(static weight => weight.Item is not 0d))
            .FoldM(0d, (sum, weight) => Conversions.Present(Values[Space.Index(point.Mesh, face[weight.Index])]).Map(value => double.FusedMultiplyAdd(value, weight.Item, sum))).As()
            .Bind(Conversions.Present);
    }

    // --- [INTEGRATION]

    public IO<(double Total, double Area)> Integral()
        => OnSource((mesh, token) => IO.lift(() => Over(mesh, token, static (points, values, triangle) => {
            double area = Vector3d.CrossProduct(points[triangle.B] - points[triangle.A], points[triangle.C] - points[triangle.A]).Length / 2d;
            double mean = (values[triangle.A] + values[triangle.B] + values[triangle.C]) / 3d;
            return double.IsFinite(mean) ? (Total: area * mean, Area: area) : default;
        }).Aggregate((Total: 0d, Area: 0d), static (sum, part) => (sum.Total + part.Total, sum.Area + part.Area),
            static (sum, other) => (sum.Total + other.Total, sum.Area + other.Area), static sum => sum)));

    // --- [LEVELS]

    public IO<Shapes<Curve>> Levels(Tolerances tolerances, Seq<double> levels, bool weld = false)
        => OnSource((mesh, token) =>
            from requested in IO.lift(() => Finite(levels))
            let contours = Contours(mesh, tolerances, levels, weld, token)
            from curves in Scopes.Transfer(levels.Map(level => Calls.Many<Curve>(() =>
                contours[level].Select(static points => new PolylineCurve(points)), minimum: 0)))
            select Shapes<Curve>.Sourced(curves, static chains => new Shapes<Curve>(chains)));

    private readonly record struct Crossing(Point3d At, int Low, int High);

    private ILookup<double, Seq<Point3d>> Contours(Mesh mesh, Tolerances tolerances, Seq<double> levels, bool weld, CancellationToken token) {
        ImmutableArray<double> cuts = [.. levels.Distinct().Order()];

        int Above(double value) => cuts.BinarySearch(value) switch { >= 0 and var exact => exact + 1, var insertion => ~insertion };

        IEnumerable<(double Level, Crossing From, Crossing To)> Crossings(Point3d[] points, double[] values, (int A, int B, int C) triangle) {
            (int a, int b, int c) = triangle;
            (int low, int high) = values[a] <= values[b] ? (a, b) : (b, a);
            (int bottom, int middle, int top) = values[c] < values[low] ? (c, low, high) : values[c] > values[high] ? (low, high, c) : (low, c, high);
            int start = Above(values[bottom]);
            int count = double.IsNaN(values[bottom] + values[middle] + values[top]) ? 0 : Above(values[top]) - start;
            return count is 0 ? [] : Cut(points, values, (bottom, middle, top), start, count);
        }

        IEnumerable<(double Level, Crossing From, Crossing To)> Cut(Point3d[] points, double[] values, (int Bottom, int Middle, int Top) corners, int start, int count) {
            return Enumerable.Range(start, count).Select(index => {
                double level = cuts[index];
                Crossing first = OnEdge(corners.Bottom, corners.Top, level);
                Crossing second = level <= values[corners.Middle] ? OnEdge(corners.Bottom, corners.Middle, level) : OnEdge(corners.Middle, corners.Top, level);
                return first.At < second.At ? (level, first, second) : (level, second, first);
            });

            Crossing OnEdge(int low, int high, double level) {
                bool atVertex = level == values[high];
                Point3d point = atVertex ? points[high] : new Line(points[low], points[high]).PointAt((level - values[low]) / (values[high] - values[low]));
                return weld ? new(point, 0, 0) : atVertex ? new(point, high, high)
                    : new(point, mesh.TopologyVertices.TopologyVertexIndex(low), mesh.TopologyVertices.TopologyVertexIndex(high));
            }
        }

        (double Level, Crossing From, Crossing To)[] segments = [.. Over(mesh, token, Crossings).SelectMany(static crossed => crossed)
            .Where(segment => segment.From.At.DistanceTo(segment.To.At) >= tolerances.Absolute)];
        return segments.Distinct()
            .GroupBy(static segment => segment.Level)
            .SelectMany(static group => Chained(toSeq(group.Select(static segment => (segment.From, segment.To))))
                .Map(trail => (Level: group.Key, Points: trail)))
            .ToLookup(static row => row.Level, static row => row.Points);
    }

    private static Seq<Seq<Point3d>> Chained(Seq<(Crossing From, Crossing To)> segments) {
        ImmutableArray<Crossing> ends = [.. segments.Bind(static segment => Seq(segment.From, segment.To))];
        FrozenDictionary<int, int> onward = Enumerable.Range(0, ends.Length).GroupBy(end => ends[end])
            .Select(static meeting => meeting.ToArray()).Where(static meeting => meeting.Length is 2)
            .SelectMany(static meeting => Seq((From: meeting[0], To: meeting[1]), (From: meeting[1], To: meeting[0])))
            .ToFrozenDictionary(static pair => pair.From, static pair => pair.To);

        Option<int> Next(int end, int start) => onward.TryGetValue(end ^ 1, out int next) && next != start ? Some(next) : None;

        (LanguageExt.HashSet<int> Walked, Seq<Seq<Point3d>> Trails) Step((LanguageExt.HashSet<int> Walked, Seq<Seq<Point3d>> Trails) held, int start) {
            Seq<int> trail = toSeq(LanguageExt.List.unfold(Some(start), current => current.Map(end => (end, Next(end, start))))).Strict();
            return (held.Walked.TryAddRange(trail.Map(static end => end / 2)),
                held.Trails.Add(trail.Add(trail[^1] ^ 1).Map(end => ends[end].At).Strict()));
        }

        return toSeq(Enumerable.Range(0, ends.Length).OrderBy(onward.ContainsKey))
            .Fold((Walked: HashSet<int>(), Trails: Seq<Seq<Point3d>>()), (held, start) => held.Walked.Contains(start / 2) ? held : Step(held, start)).Trails;
    }

    // --- [TRIANGLES]

    private ParallelQuery<T> Over<T>(Mesh mesh, CancellationToken token, Func<Point3d[], double[], (int A, int B, int C), T> read) {
        Point3d[] points = mesh.Vertices.ToPoint3dArray();
        int[] corners = mesh.Faces.ToIntArray(asTriangles: false);
        _ = mesh.TopologyVertices.Count;
        double[] values = Space == MeshVertexSpace.Vertex
            ? [.. Values]
            : [.. ParallelEnumerable.Range(0, points.Length).AsOrdered().WithCancellation(token).Select(vertex => Values[Space.Index(mesh, vertex)])];
        return ParallelEnumerable.Range(0, corners.Length / 2).AsOrdered().WithCancellation(token)
            .Select(half => (Start: half / 2 * 4, Second: int.IsOddInteger(half)))
            .Where(half => !half.Second || corners[half.Start + 2] != corners[half.Start + 3])
            .Select(half => read(points, values, half.Second
                ? (corners[half.Start + 2], corners[half.Start + 3], corners[half.Start])
                : (corners[half.Start], corners[half.Start + 1], corners[half.Start + 2])));
    }
}

public readonly union Relief(MeshDisplacementInfo, ScalarField, MeshField) {
    internal IO<Unit> Raise(Mesh mesh)
        => this switch {
            ScalarField field => MeshField.Of(mesh, MeshVertexSpace.TopologyVertex, field).Bind(heights => Raised(mesh, heights)),
            MeshField heights => Raised(mesh, heights),
            MeshDisplacementInfo => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, nameof(Mesh.WithDisplacement))),
            null => IO.fail<Unit>(Fault.Of(RhinoReason.Missing, nameof(Relief))),
        };

    private static IO<Unit> Raised(Mesh mesh, MeshField heights)
        => from counted in IO.lift(() => Fault.Unless(heights.Space.Count(mesh) == heights.Values.Count, RhinoReason.Mismatched, (heights.Space, heights.Values.Count)))
           from ready in Calls.Accepted(() => mesh.Normals.Count == mesh.Vertices.Count || mesh.Normals.ComputeNormals())
           from token in cancelToken
           from moved in IO.lift(() => Moved(mesh, heights, token))
           from written in IO.lift(() => Write(mesh, moved))
           from rebuilt in IO.lift(mesh.RebuildNormals)
           select unit;

    private static unsafe Point3d[] Moved(Mesh mesh, MeshField heights, CancellationToken token) {
        Point3d[] points = mesh.Vertices.ToPoint3dArray();
        MeshTopologyVertexList places = mesh.TopologyVertices;
        int count = places.Count;
        using MeshUnsafeLock data = mesh.GetUnsafeLock(writable: false);
        Vector3f* normals = data.NormalVector3fArray(out _);
        _ = Parallel.For(0, count, new ParallelOptions { CancellationToken = token }, place => {
            int[] corners = places.MeshVertexIndices(place);
            Vector3d outward = corners.Aggregate(Vector3d.Zero, (sum, corner) => sum + normals[corner]);
            double height = heights.Space == MeshVertexSpace.TopologyVertex ? heights.Values[place] : corners.Average(corner => heights.Values[corner]);
            Vector3d move = double.IsFinite(height) && outward.Unitize() ? outward * height : Vector3d.Zero;
            foreach (int corner in corners) points[corner] += move;
        });
        return points;
    }

    private static unsafe void Write(Mesh mesh, Point3d[] points) {
        bool precise = mesh.Vertices.UseDoublePrecisionVertices;
        mesh.Vertices.UseDoublePrecisionVertices = true;
        using (MeshUnsafeLock data = mesh.GetUnsafeLock(writable: true)) points.CopyTo(new Span<Point3d>(data.VertexPoint3dArray(out int count), count));
        mesh.Vertices.UseDoublePrecisionVertices = precise;
    }
}

public sealed record ImplicitMesh(int Resolution) : IOperation<ScalarField, Shapes<Mesh>> {
    public double Level { get; init; }

    public int RootSteps { get; init; } = 4;

    public Option<BoundingBox> Within { get; init; }

    public IO<Shapes<Mesh>> Run(Conditions conditions, ScalarField field)
        => (from grid in IO.lift(() => Gridded(field))
            let positioned = Transform.Translation(grid.Origin - Point3d.Origin) * Transform.Scale(Point3d.Origin, grid.Cell)
            from token in cancelToken
            from made in Scopes.Captured(() => {
                Atom<Option<(Point3d Point, double Distance)>> rejected = Atom(Option<(Point3d Point, double Distance)>.None);
                Mesh? meshed = Mesh.CreateFromIsosurface(point => {
                    Point3d world = positioned * point;
                    double distance = token.IsCancellationRequested ? 0d : (field.Distance(world.ToVector3D()) - Level) / grid.Cell;
                    return double.IsFinite(distance) ? distance : ignore(rejected.Swap(prior => prior | Some((Point: world, Distance: distance)))).Return(0d);
                }, grid.Box, grid.Resolution, RootSteps);
                return (Mesh: meshed, Rejected: rejected.Value);
            }, static result => [result.Mesh])
            from accepted in IO.lift(token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(made.Rejected.IsNone, RhinoReason.Invalid, made.Rejected))
            from mesh in Calls.Of(() => made.Mesh)
            from precise in IO.lift(() => mesh.Vertices.UseDoublePrecisionVertices = true)
            from moved in Calls.Accepted(() => mesh.Transform(positioned))
            select new Shapes<Mesh>(mesh)).BracketFail();

    private Fin<(Point3d Origin, BoundingBox Box, double Cell, int Resolution)> Gridded(ScalarField field)
        => from sized in Fault.Unless(Resolution is > 0 and < int.MaxValue - 2 && RootSteps > 0, RhinoReason.OutOfRange, (Resolution, RootSteps))
           from level in Fault.Ensure(Level, RhinoMath.IsValidDouble, RhinoReason.OutOfRange)
           from found in Within.Match(
               Some: given => (Box: given, Resolution),
               None: () => Conversions.Required(field.BoundsAt(level), subject: level)
                   .Bind(bounds => bounds.Inflated(bounds.ToBoundingBox().Diagonal.MaximumCoordinate / Resolution)
                       .MapFail(error => Fault.Contextualize(error, RhinoReason.OutOfRange, bounds)))
                   .Map(inflated => (Box: inflated.ToBoundingBox(), Resolution: Resolution + 2)))
           from valid in Fault.Unless(found.Box.IsValid && found.Box.IsDegenerate(0d) is 0, RhinoReason.Invalid, found.Box)
           let cell = found.Box.Diagonal.MinimumCoordinate / found.Resolution
           let span = found.Box.Diagonal / cell
           let samples = (double.Floor(span.X) + 1d) * (double.Floor(span.Y) + 1d) * (double.Floor(span.Z) + 1d)
           from fits in Fault.Unless(samples <= System.Array.MaxLength, RhinoReason.OutOfRange, (found.Box, found.Resolution))
           select (found.Box.Min, new BoundingBox(Point3d.Origin, new Point3d(span.X, span.Y, span.Z)), cell, found.Resolution);
}
