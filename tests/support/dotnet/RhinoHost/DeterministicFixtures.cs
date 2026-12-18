using System.Drawing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Benchmarking;
using Rhino;
using Rhino.DocObjects;
using Rhino.Geometry.Collections;

namespace Rasm.RhinoCommon.Host;

public sealed record SceneSpec(
    int LayerCount = 12,
    int CurveCount = 100,
    int SurfaceCount = 16,
    int BrepCount = 40,
    int MeshResolution = 40,
    int BlockDefinitionCount = 8,
    int InstancesPerBlock = 2,
    uint Seed = DeterministicLcg.DefaultSeed,
    int ObjectsPerBlock = 3);

public sealed record SceneSummary(int ObjectCount, BoundingBox Bounds);

public static class DeterministicFixtures {
    public static NurbsCurve CreateNurbsCurve(int controlPointCount = 200, int degree = 3, double span = 100d, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfLessThan(degree, 1);
        ArgumentOutOfRangeException.ThrowIfLessThanOrEqual(controlPointCount, degree);
        RequireDistance(span);
        return BuildCurve(new DeterministicLcg(seed), controlPointCount, degree, span, Vector3d.Zero).Shape;
    }

    public static Mesh CreateGridMesh(int xCount, int yCount, double extent = 100d, double perturbation = 0d, uint seed = DeterministicLcg.DefaultSeed) {
        ValidateGrid(xCount, yCount);
        RequireDistance(extent);
        RequireDistance(perturbation, allowZero: true);
        Interval range = new(0d, extent);
        return PrepareMesh(Mesh.CreateFromPlane(Plane.WorldXY, range, range, xCount, yCount), new DeterministicLcg(seed), perturbation).Shape;
    }

    public static ImmutableArray<Mesh> CreateClosedMeshBoxes(
        int count, int subdivisions = 4, double cellSize = 10d, double perturbation = 0.25d, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(subdivisions);
        RequireDistance(cellSize);
        RequireDistance(perturbation, allowZero: true);
        _ = checked(6 * subdivisions * subdivisions);
        int columns = GridColumns(count);
        return GenerateGeometry(new DeterministicLcg(seed), count, (rng, index) => {
            Vector3d offset = GridOffset(index, columns, cellSize * 1.35d);
            (double scale, DeterministicLcg next) = rng.NextRange(cellSize * 0.6d, cellSize);
            Point3d origin = Point3d.Origin + offset;
            BoundingBox bounds = new(origin, origin + new Vector3d(scale, scale, scale));
            return PrepareMesh(Mesh.CreateFromBox(bounds, subdivisions, subdivisions, subdivisions), next, perturbation, closed: true);
        }).Shapes;
    }

    public static ImmutableArray<BoundingBox> CreateBoundingBoxes(
        int count, double spread = 500d, double minSize = 1d, double maxSize = 25d, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        RequireDistance(spread, allowZero: true);
        RequireDistance(minSize);
        RequireDistance(maxSize);
        ArgumentOutOfRangeException.ThrowIfLessThan(maxSize, minSize);
        return new DeterministicLcg(seed).Generate(count, (rng, _) => {
            (Point3d center, DeterministicLcg centered) = SamplePoint(rng, spread);
            (Vector3d size, DeterministicLcg next) = SampleVector(centered, minSize, maxSize);
            Vector3d half = size * 0.5d;
            return (new BoundingBox(center - half, center + half), next);
        }).Items;
    }

    public static SceneSummary PopulateScene(RhinoDoc doc, SceneSpec spec) {
        ArgumentNullException.ThrowIfNull(doc);
        ArgumentNullException.ThrowIfNull(spec);
        ArgumentOutOfRangeException.ThrowIfNegative(spec.LayerCount, nameof(spec.LayerCount));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.CurveCount, nameof(spec.CurveCount));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.SurfaceCount, nameof(spec.SurfaceCount));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.BrepCount, nameof(spec.BrepCount));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.MeshResolution, nameof(spec.MeshResolution));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.BlockDefinitionCount, nameof(spec.BlockDefinitionCount));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.InstancesPerBlock, nameof(spec.InstancesPerBlock));
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(spec.ObjectsPerBlock, nameof(spec.ObjectsPerBlock));
        _ = checked((spec.MeshResolution + 1) * (spec.MeshResolution + 1));
        _ = checked(spec.BlockDefinitionCount * spec.ObjectsPerBlock);
        int direct = checked(spec.CurveCount + spec.SurfaceCount + spec.BrepCount);
        int grids = spec.MeshResolution > 0 ? 1 : 0;
        int objects = checked(direct + grids + spec.BlockDefinitionCount * spec.InstancesPerBlock);

        int[] layers = AddLayers(doc, spec.LayerCount, new DeterministicLcg(spec.Seed));
        using ObjectAttributes attributes = new() { LayerIndex = doc.Layers.CurrentLayerIndex };

        BoundingBox AddShapes<T>(BoundingBox initial, int count, uint seed, int first, Func<DeterministicLcg, int, int, (T Shape, DeterministicLcg Next)> build)
            where T : GeometryBase {
            int columns = GridColumns(count);
            return Enumerable.Range(0, count).Aggregate((Rng: new DeterministicLcg(seed), Bounds: initial), (state, index) => {
                (T shape, DeterministicLcg next) = build(state.Rng, index, columns);
                using (shape) {
                    if (layers.Length > 0)
                        attributes.LayerIndex = layers[(first + index) % layers.Length];

                    return doc.Objects.Add(shape, attributes) != Guid.Empty
                        ? (next, BoundingBox.Union(state.Bounds, shape.GetBoundingBox(accurate: false)))
                        : throw new InvalidOperationException(FormattableString.Invariant($"Rhino declined fixture {typeof(T).Name} {index}."));
                }
            }).Bounds;
        }

        const double CurveSpan = 80d;
        const double SurfaceExtent = 25d;
        BoundingBox curves = AddShapes(BoundingBox.Empty, spec.CurveCount, unchecked(spec.Seed + 1u), 0,
            static (rng, index, columns) => BuildCurve(rng, 64, 3, CurveSpan, GridOffset(index, columns, CurveSpan * 0.25d)));
        BoundingBox surfaces = AddShapes(curves, spec.SurfaceCount, unchecked(spec.Seed + 2u), spec.CurveCount,
            static (rng, index, columns) => BuildSurface(rng, SurfaceExtent, GridOffset(index, columns, SurfaceExtent * 1.25d)));
        BoundingBox solids = AddShapes(surfaces, spec.BrepCount, unchecked(spec.Seed + 3u), spec.CurveCount + spec.SurfaceCount,
            static (rng, index, columns) => BuildBox(rng, GridOffset(index, columns, 8d * 1.4d), 8d, 2d));
        BoundingBox bounds = AddShapes(solids, grids, unchecked(spec.Seed + 4u), direct,
            (rng, _, _) => (CreateGridMesh(spec.MeshResolution, spec.MeshResolution, perturbation: 0.75d, seed: rng.State), rng));
        return new SceneSummary(objects, AddBlocks(doc, spec, bounds));
    }

    private static int[] AddLayers(RhinoDoc doc, int count, DeterministicLcg seed) {
        int[] layers = new int[count];
        _ = seed.Generate(layers.AsSpan(), (rng, index) => {
            (int r, DeterministicLcg red) = rng.NextInt(32, 240);
            (int g, DeterministicLcg green) = red.NextInt(32, 240);
            (int b, DeterministicLcg next) = green.NextInt(32, 240);
            using Layer layer = new() {
                Color = Color.FromArgb(r, g, b),
                ParentLayerId = index % 3 is 0 ? Guid.Empty : doc.Layers[layers[index - 1]].Id,
            };
            return doc.Layers.Add(layer) is var added and >= 0
                ? (added, next)
                : throw new InvalidOperationException(FormattableString.Invariant($"Rhino declined fixture layer {index}."));
        });
        return layers;
    }

    private static BoundingBox AddBlocks(RhinoDoc doc, SceneSpec spec, BoundingBox initial) {
        int columns = GridColumns(spec.ObjectsPerBlock);
        return Enumerable.Range(0, spec.BlockDefinitionCount).Aggregate(
            (Rng: new DeterministicLcg(unchecked(spec.Seed + 5u)), Bounds: initial), (state, definition) => {
                (ImmutableArray<Brep> parts, DeterministicLcg next) = GenerateGeometry(state.Rng, spec.ObjectsPerBlock,
                    (rng, index) => BuildBox(rng, GridOffset(index, columns, 4d * 1.4d), 4d, 0.5d));
                try {
                    string name = doc.InstanceDefinitions.GetUnusedInstanceDefinitionName();
                    int id = doc.InstanceDefinitions.Add(name, "", Point3d.Origin, parts) is var added and >= 0
                        ? added
                        : throw new InvalidOperationException($"Rhino declined fixture block '{name}'.");
                    Point3d[] memberCorners = spec.InstancesPerBlock == 0
                        ? []
                        : [.. parts.SelectMany(static part => part.GetBoundingBox(accurate: false).GetCorners())];
                    return Enumerable.Range(0, spec.InstancesPerBlock).Aggregate((Rng: next, state.Bounds), (current, index) => {
                        (Point3d origin, DeterministicLcg point) = SamplePoint(current.Rng, 120d);
                        (double angle, DeterministicLcg after) = point.NextRange(0d, double.Tau);
                        Transform pose = Transform.Translation(origin.X, origin.Y, origin.Z + definition * 2d)
                            * Transform.Rotation(angle, Vector3d.ZAxis, Point3d.Origin);
                        return doc.Objects.AddInstanceObject(id, pose) != Guid.Empty
                            ? (after, BoundingBox.Union(current.Bounds, new BoundingBox(memberCorners, pose)))
                            : throw new InvalidOperationException(FormattableString.Invariant($"Rhino declined instance {index} of fixture block '{name}'."));
                    });
                } finally {
                    foreach (Brep part in parts)
                        part.Dispose();
                }
            }).Bounds;
    }

    private static (NurbsCurve Shape, DeterministicLcg Next) BuildCurve(DeterministicLcg rng, int count, int degree, double span, Vector3d offset) {
        double step = span / (count - 1);
        double jitter = step * 0.35d;
        (ImmutableArray<Point3d> points, DeterministicLcg next) = rng.Generate(count, (cursor, index) => {
            double t = index / (double)(count - 1);
            (Vector3d delta, DeterministicLcg after) = SampleVector(cursor, -jitter, jitter);
            return (new Point3d(index * step, double.Sin(t * double.Tau * 2d) * (span * 0.15d),
                double.Cos(t * double.Tau) * (span * 0.1d)) + delta + offset, after);
        });
        return (RequireGeometry(NurbsCurve.Create(periodic: false, degree, points)), next);
    }

    private static (NurbsSurface Shape, DeterministicLcg Next) BuildSurface(DeterministicLcg rng, double extent, Vector3d offset) {
        const int Side = 10;
        (ImmutableArray<Point3d> points, DeterministicLcg next) = rng.Generate(Side * Side, (state, index) => {
            double u = index / Side / (double)(Side - 1);
            double v = index % Side / (double)(Side - 1);
            (double noise, DeterministicLcg after) = state.NextSigned();
            double z = (double.Sin(u * double.Tau) * double.Cos(v * double.Tau) + noise * 0.25d) * 2.5d;
            return (new Point3d(u * extent, v * extent, z) + offset, after);
        });
        return (RequireGeometry(NurbsSurface.CreateFromPoints(points, Side, Side, 3, 3)), next);
    }

    private static (Brep Shape, DeterministicLcg Next) BuildBox(DeterministicLcg rng, Vector3d offset, double size, double jitter) {
        (Point3d corner, DeterministicLcg located) = SamplePoint(rng, jitter);
        (Vector3d span, DeterministicLcg next) = SampleVector(located, size * 0.5d, size * 1.1d);
        Point3d min = corner + offset;
        return (RequireGeometry(Brep.CreateFromBox(new BoundingBox(min, min + span))), next);
    }

    private static (Mesh Shape, DeterministicLcg Next) PrepareMesh(Mesh? created, DeterministicLcg rng, double amplitude, bool closed = false) {
        Mesh mesh = created ?? throw new InvalidOperationException("Rhino could not construct the fixture mesh.");
        try {
            if (closed && amplitude > 0d)
                _ = mesh.Vertices.CombineIdentical(ignoreNormals: true, ignoreAdditional: true);

            DeterministicLcg next = amplitude > 0d ? PerturbMesh(mesh.Vertices, rng, amplitude) : rng;
            return mesh.Compact() && mesh.Normals.ComputeNormals() && mesh.IsValid && (!closed || mesh.IsClosed)
                ? (mesh, next)
                : throw new InvalidOperationException("Rhino could not finish the fixture mesh.");
        } catch {
            mesh.Dispose();
            throw;
        }
    }

    private static DeterministicLcg PerturbMesh(MeshVertexList vertices, DeterministicLcg rng, double amplitude)
        => Enumerable.Range(0, vertices.Count).Aggregate(rng, (cursor, index) => {
            (Vector3d delta, DeterministicLcg next) = SampleVector(cursor, -1d, 1d);
            Point3d point = vertices.Point3dAt(index) + delta * amplitude;
            return vertices.SetVertex(index, point)
                ? next
                : throw new InvalidOperationException(FormattableString.Invariant($"Rhino declined displacement of fixture vertex {index}."));
        });

    private static (ImmutableArray<T> Shapes, DeterministicLcg Next) GenerateGeometry<T>(
        DeterministicLcg seed, int count, Func<DeterministicLcg, int, (T Shape, DeterministicLcg Next)> build) where T : GeometryBase {
        T[] shapes = new T[count];
        try {
            DeterministicLcg next = seed.Generate(shapes.AsSpan(), build);
            return (ImmutableCollectionsMarshal.AsImmutableArray(shapes), next);
        } catch {
            foreach (T? shape in shapes)
                shape?.Dispose();

            throw;
        }
    }

    private static T RequireGeometry<T>(T? geometry) where T : GeometryBase {
        try {
            return geometry is { IsValid: true } ? geometry : throw new InvalidOperationException($"Rhino could not construct fixture {typeof(T).Name}.");
        } catch {
            geometry?.Dispose();
            throw;
        }
    }

    private static void RequireDistance(double value, bool allowZero = false, [CallerArgumentExpression(nameof(value))] string? parameter = null) {
        if (value is not (>= 0d and < double.PositiveInfinity) || (!allowZero && value == 0d))
            throw new ArgumentOutOfRangeException(parameter, value, "Fixture distances must be finite and within range.");
    }

    private static void ValidateGrid(int xCount, int yCount) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(xCount);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(yCount);
        _ = checked((xCount + 1) * (yCount + 1));
    }

    private static int GridColumns(int count) => (int)double.Ceiling(double.Sqrt(count));

    private static Vector3d GridOffset(int index, int columns, double pitch) => new(index % columns * pitch, index / columns * pitch, 0d);

    private static (Point3d Value, DeterministicLcg Next) SamplePoint(DeterministicLcg rng, double span) {
        (Vector3d value, DeterministicLcg next) = SampleVector(rng, -1d, 1d);
        return (Point3d.Origin + value * span, next);
    }

    private static (Vector3d Value, DeterministicLcg Next) SampleVector(DeterministicLcg rng, double min, double max)
        => rng.NextTriple(min, max, static (x, y, z) => new Vector3d(x, y, z));
}
