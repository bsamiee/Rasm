using System.Drawing;
using System.Globalization;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.Benchmarks.Rhino;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct DeterministicLcg(uint State) {

    // --- [CONSTANTS]

    private const uint Multiplier = 1_664_525u;
    private const uint Increment = 1_013_904_223u;
    private const double Scale = 1d / 4_294_967_296d;

    // --- [TRANSITIONS]

    public (uint Value, DeterministicLcg Next) NextUInt32() =>
        unchecked((State * Multiplier) + Increment) switch {
            var next => (next, new DeterministicLcg(next)),
        };

    public (double Value, DeterministicLcg Next) NextUnit() =>
        NextUInt32() switch {
            var (raw, next) => (raw * Scale, next),
        };

    public (double Value, DeterministicLcg Next) NextSigned() =>
        NextUnit() switch {
            var (unitValue, next) => ((unitValue * 2d) - 1d, next),
        };

    public (double Value, DeterministicLcg Next) NextRange(double min, double max) =>
        NextUnit() switch {
            var (unitValue, next) => (min + ((max - min) * unitValue), next),
        };

    public (int Value, DeterministicLcg Next) NextInt(int minInclusive, int maxExclusive) {
        ArgumentOutOfRangeException.ThrowIfLessThanOrEqual(maxExclusive, minInclusive);
        (uint raw, DeterministicLcg next) = NextUInt32();
        uint span = unchecked((uint)(maxExclusive - minInclusive));
        return (minInclusive + (int)(raw % span), next);
    }

    public (Point3d Value, DeterministicLcg Next) NextPoint(double span) {
        (double x, DeterministicLcg s1) = NextRange(-span, span);
        (double y, DeterministicLcg s2) = s1.NextRange(-span, span);
        (double z, DeterministicLcg s3) = s2.NextRange(-span, span);
        return (new Point3d(x, y, z), s3);
    }

    public (Vector3d Value, DeterministicLcg Next) NextVector(double amplitude) {
        (double dx, DeterministicLcg s1) = NextSigned();
        (double dy, DeterministicLcg s2) = s1.NextSigned();
        (double dz, DeterministicLcg s3) = s2.NextSigned();
        return (new Vector3d(dx * amplitude, dy * amplitude, dz * amplitude), s3);
    }

    public (Color Value, DeterministicLcg Next) NextColor() {
        (int r, DeterministicLcg s1) = NextInt(32, 240);
        (int g, DeterministicLcg s2) = s1.NextInt(32, 240);
        (int b, DeterministicLcg s3) = s2.NextInt(32, 240);
        return (Color.FromArgb(255, r, g, b), s3);
    }

    public (ImmutableArray<T> Items, DeterministicLcg Next) Generate<T>(int count, Func<DeterministicLcg, int, (T Value, DeterministicLcg Next)> step) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ImmutableArray<T>.Builder builder = ImmutableArray.CreateBuilder<T>(count);
        DeterministicLcg cursor = this;
        for (int index = 0; index < count; index++) {
            (T value, cursor) = step(cursor, index);
            builder.Add(value);
        }
        return (builder.MoveToImmutable(), cursor);
    }

    public (ImmutableArray<T> Shuffled, DeterministicLcg Next) Shuffle<T>(ReadOnlySpan<T> items) {
        T[] buffer = items.ToArray();
        DeterministicLcg cursor = this;
        for (int index = buffer.Length - 1; index > 0; index--) {
            (int swapAt, cursor) = cursor.NextInt(0, index + 1);
            (buffer[index], buffer[swapAt]) = (buffer[swapAt], buffer[index]);
        }
        return ([.. buffer], cursor);
    }
}

public sealed record SceneSpec(
    int LayerCount = 12,
    int CurveCount = 100,
    int SurfaceCount = 16,
    int BrepCount = 40,
    int MeshResolution = 40,
    int BlockDefinitionCount = 8,
    int InstancesPerBlock = 2,
    uint Seed = DeterministicFixtures.DefaultSeed);

public sealed record SceneSummary(int LayerCount, int ObjectCount, int BlockDefinitionCount, BoundingBox Bounds);

public sealed record File3dmSpec(
    int LayerCount,
    int MeshCount,
    int MeshResolution,
    int CurveCount,
    int BrepCount,
    int PointCount,
    double Perturbation = 0.25d,
    uint Seed = DeterministicFixtures.DefaultSeed) {
    public static File3dmSpec Small { get; } = new(LayerCount: 100, MeshCount: 60, MeshResolution: 100, CurveCount: 2_000, BrepCount: 200, PointCount: 1_000);

    public static File3dmSpec Full { get; } = new(LayerCount: 500, MeshCount: 300, MeshResolution: 100, CurveCount: 10_000, BrepCount: 1_000, PointCount: 5_000);

    public static File3dmSpec RegularGridPathology { get; } = new(LayerCount: 16, MeshCount: 50, MeshResolution: 100, CurveCount: 0, BrepCount: 0, PointCount: 0, Perturbation: 0d);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DeterministicFixtures {

    // --- [CONSTANTS]

    public const uint DefaultSeed = 42u;

    // --- [CURVES]

    public static NurbsCurve CreateNurbsCurve(int controlPointCount = 200, int degree = 3, double span = 100d, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfLessThan(degree, 1);
        ArgumentOutOfRangeException.ThrowIfLessThan(controlPointCount, degree + 1);
        return BuildCurve(new DeterministicLcg(seed), controlPointCount, degree, span, Vector3d.Zero).Curve;
    }

    public static ImmutableArray<NurbsCurve> CreateNurbsCurves(int count, int controlPointCount = 200, int degree = 3, double span = 100d, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfLessThan(degree, 1);
        ArgumentOutOfRangeException.ThrowIfLessThan(controlPointCount, degree + 1);
        return new DeterministicLcg(seed)
            .Generate(count, (rng, index) => BuildCurve(rng, controlPointCount, degree, span, GridOffset(index, count, span * 0.25d)))
            .Items;
    }

    public static ImmutableArray<(int CurveIndex, double Parameter)> CreateShuffledCurveQueries(ImmutableArray<NurbsCurve> curves, int queryCount, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(curves.Length, nameof(curves));
        ArgumentOutOfRangeException.ThrowIfNegative(queryCount);
        (ImmutableArray<(int CurveIndex, double Parameter)> queries, DeterministicLcg next) = new DeterministicLcg(seed)
            .Generate(queryCount, (rng, index) => {
                int curveIndex = index % curves.Length;
                (double fraction, DeterministicLcg after) = rng.NextUnit();
                return ((curveIndex, curves[curveIndex].Domain.ParameterAt(fraction)), after);
            });
        return next.Shuffle(queries.AsSpan()).Shuffled;
    }

    private static (NurbsCurve Curve, DeterministicLcg Next) BuildCurve(DeterministicLcg rng, int controlPointCount, int degree, double span, Vector3d offset) {
        double step = span / (controlPointCount - 1);
        double jitter = step * 0.35d;
        (ImmutableArray<Point3d> points, DeterministicLcg next) = rng.Generate(controlPointCount, (cursor, index) => {
            double t = index / (double)(controlPointCount - 1);
            (double jx, DeterministicLcg s1) = cursor.NextRange(-jitter, jitter);
            (double jy, DeterministicLcg s2) = s1.NextRange(-jitter, jitter);
            (double jz, DeterministicLcg s3) = s2.NextRange(-jitter, jitter);
            return (new Point3d(
                (index * step) + jx + offset.X,
                (double.Sin(t * double.Tau * 2d) * (span * 0.15d)) + jy + offset.Y,
                (double.Cos(t * double.Tau) * (span * 0.1d)) + jz + offset.Z), s3);
        });
        return (RequireGeometry(() => NurbsCurve.Create(periodic: false, degree, points), "NURBS curve"), next);
    }

    // --- [SURFACES]

    public static NurbsSurface CreateNurbsSurface(int uCount = 16, int vCount = 16, int uDegree = 3, int vDegree = 3, double extent = 100d, double amplitude = 5d, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfLessThan(uCount, uDegree + 1);
        ArgumentOutOfRangeException.ThrowIfLessThan(vCount, vDegree + 1);
        return BuildSurface(new DeterministicLcg(seed), uCount, vCount, uDegree, vDegree, extent, amplitude, Vector3d.Zero).Surface;
    }

    public static ImmutableArray<NurbsSurface> CreateNurbsSurfaces(int count, int uCount = 16, int vCount = 16, int uDegree = 3, int vDegree = 3, double extent = 100d, double amplitude = 5d, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfLessThan(uCount, uDegree + 1);
        ArgumentOutOfRangeException.ThrowIfLessThan(vCount, vDegree + 1);
        return new DeterministicLcg(seed)
            .Generate(count, (rng, index) => BuildSurface(rng, uCount, vCount, uDegree, vDegree, extent, amplitude, GridOffset(index, count, extent * 1.25d)))
            .Items;
    }

    private static (NurbsSurface Surface, DeterministicLcg Next) BuildSurface(DeterministicLcg rng, int uCount, int vCount, int uDegree, int vDegree, double extent, double amplitude, Vector3d offset) {
        (ImmutableArray<Point3d> points, DeterministicLcg next) = rng.Generate(uCount * vCount, (cursor, flatIndex) => {
            double su = flatIndex / vCount / (double)(uCount - 1);
            double sv = flatIndex % vCount / (double)(vCount - 1);
            (double noise, DeterministicLcg after) = cursor.NextSigned();
            double z = ((double.Sin(su * double.Tau) * double.Cos(sv * double.Tau)) + (noise * 0.25d)) * amplitude;
            return (new Point3d((su * extent) + offset.X, (sv * extent) + offset.Y, z + offset.Z), after);
        });
        return (RequireGeometry(() => NurbsSurface.CreateFromPoints(points, uCount, vCount, uDegree, vDegree), "NURBS surface"), next);
    }

    // --- [BREPS]

    public static ImmutableArray<Brep> CreateBrepBoxes(int count, double cellSize = 10d, double jitter = 2.5d, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(cellSize);
        return new DeterministicLcg(seed)
            .Generate(count, (rng, index) => BuildBrepBox(rng, index, count, cellSize, jitter))
            .Items;
    }

    public static ImmutableArray<Brep> CreateBrepSurfaces(int count, int uCount = 12, int vCount = 12, double extent = 20d, double amplitude = 2d, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfLessThan(uCount, 4);
        ArgumentOutOfRangeException.ThrowIfLessThan(vCount, 4);
        return new DeterministicLcg(seed)
            .Generate(count, (rng, index) => {
                (NurbsSurface surface, DeterministicLcg next) = BuildSurface(rng, uCount, vCount, uDegree: 3, vDegree: 3, extent, amplitude, GridOffset(index, count, extent * 1.25d));
                using (surface)
                    return (RequireGeometry(() => Brep.CreateFromSurface(surface), "surface Brep"), next);
            })
            .Items;
    }

    private static (Brep Brep, DeterministicLcg Next) BuildBrepBox(DeterministicLcg rng, int index, int count, double cellSize, double jitter) {
        Vector3d origin = GridOffset(index, count, cellSize * 1.4d);
        (double ox, DeterministicLcg s1) = rng.NextRange(-jitter, jitter);
        (double oy, DeterministicLcg s2) = s1.NextRange(-jitter, jitter);
        (double oz, DeterministicLcg s3) = s2.NextRange(-jitter, jitter);
        (double sx, DeterministicLcg s4) = s3.NextRange(cellSize * 0.5d, cellSize * 1.1d);
        (double sy, DeterministicLcg s5) = s4.NextRange(cellSize * 0.5d, cellSize * 1.1d);
        (double sz, DeterministicLcg s6) = s5.NextRange(cellSize * 0.5d, cellSize * 1.1d);
        Point3d min = new(origin.X + ox, origin.Y + oy, origin.Z + oz);
        Point3d max = new(min.X + sx, min.Y + sy, min.Z + sz);
        return (RequireGeometry(() => Brep.CreateFromBox(new BoundingBox(min, max)), "box Brep"), s6);
    }

    // --- [MESHES]

    public static Mesh CreateGridMesh(int xCount, int yCount, double extent = 100d, double perturbation = 0d, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(xCount);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(yCount);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(extent);
        Interval range = new(0d, extent);
        Mesh mesh = RequireGeometry(() => Mesh.CreateFromPlane(Plane.WorldXY, range, range, xCount, yCount), "grid mesh");
        if (perturbation > 0d)
            _ = PerturbMesh(mesh, new DeterministicLcg(seed), perturbation);
        mesh.Normals.ComputeNormals();
        mesh.Compact();
        return mesh;
    }

    public static ImmutableArray<Mesh> CreateClosedMeshBoxes(int count, int subdivisions = 4, double cellSize = 10d, double perturbation = 0.25d, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(subdivisions);
        return new DeterministicLcg(seed)
            .Generate(count, (rng, index) => {
                Vector3d origin = GridOffset(index, count, cellSize * 1.35d);
                (double scale, DeterministicLcg next) = rng.NextRange(cellSize * 0.6d, cellSize);
                BoundingBox bounds = new(new Point3d(origin.X, origin.Y, origin.Z), new Point3d(origin.X + scale, origin.Y + scale, origin.Z + scale));
                Mesh mesh = RequireGeometry(() => Mesh.CreateFromBox(bounds, subdivisions, subdivisions, subdivisions), "box mesh");
                DeterministicLcg after = perturbation > 0d ? PerturbMesh(mesh, next, perturbation) : next;
                mesh.Normals.ComputeNormals();
                mesh.Compact();
                return (mesh, after);
            })
            .Items;
    }

    private static DeterministicLcg PerturbMesh(Mesh mesh, DeterministicLcg rng, double amplitude) {
        DeterministicLcg cursor = rng;
        int vertexCount = mesh.Vertices.Count;
        for (int index = 0; index < vertexCount; index++) {
            Point3d point = mesh.Vertices.Point3dAt(index);
            (Vector3d delta, cursor) = cursor.NextVector(amplitude);
            mesh.Vertices.SetVertex(index, point + delta);
        }
        return cursor;
    }

    // --- [SPATIAL]

    public static ImmutableArray<BoundingBox> CreateBoundingBoxes(int count, double spread = 500d, double minSize = 1d, double maxSize = 25d, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(minSize);
        ArgumentOutOfRangeException.ThrowIfLessThan(maxSize, minSize);
        return new DeterministicLcg(seed)
            .Generate(count, (rng, _) => {
                (Point3d center, DeterministicLcg s1) = rng.NextPoint(spread);
                (double dx, DeterministicLcg s2) = s1.NextRange(minSize, maxSize);
                (double dy, DeterministicLcg s3) = s2.NextRange(minSize, maxSize);
                (double dz, DeterministicLcg s4) = s3.NextRange(minSize, maxSize);
                Vector3d half = new(dx * 0.5d, dy * 0.5d, dz * 0.5d);
                return (new BoundingBox(center - half, center + half), s4);
            })
            .Items;
    }

    // --- [ARCHIVES]

    public static File3dm CreateFile3dmCorpus(File3dmSpec spec) {
        File3dm archive = new();
        DeterministicLcg rng = new(spec.Seed);
        for (int index = 0; index < spec.LayerCount; index++) {
            (Color color, rng) = rng.NextColor();
            Layer layer = new() { Name = string.Create(CultureInfo.InvariantCulture, $"CorpusLayer_{index:D4}"), Color = color };
            archive.AllLayers.Add(layer);
        }
        int layerCount = int.Max(1, archive.AllLayers.Count);
        for (int index = 0; index < spec.MeshCount; index++) {
            using Mesh mesh = CreateGridMesh(spec.MeshResolution, spec.MeshResolution, extent: 100d, spec.Perturbation, unchecked(spec.Seed + (uint)(index * 17)));
            using ObjectAttributes attributes = new() { LayerIndex = index % layerCount };
            if (archive.Objects.AddMesh(mesh, attributes) == Guid.Empty)
                throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Failed to add corpus mesh {index}."));
        }
        foreach ((int index, NurbsCurve curve) in CreateNurbsCurves(spec.CurveCount, controlPointCount: 32, degree: 3, span: 80d, unchecked(spec.Seed + 1_000u)).Index()) {
            using (curve) {
                using ObjectAttributes attributes = new() { LayerIndex = index % layerCount };
                if (archive.Objects.AddCurve(curve, attributes) == Guid.Empty)
                    throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Failed to add corpus curve {index}."));
            }
        }
        foreach ((int index, Brep brep) in CreateBrepBoxes(spec.BrepCount, cellSize: 8d, jitter: 2d, unchecked(spec.Seed + 2_000u)).Index()) {
            using (brep) {
                using ObjectAttributes attributes = new() { LayerIndex = index % layerCount };
                if (archive.Objects.AddBrep(brep, attributes) == Guid.Empty)
                    throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Failed to add corpus Brep {index}."));
            }
        }
        for (int index = 0; index < spec.PointCount; index++) {
            (Point3d point, rng) = rng.NextPoint(250d);
            using ObjectAttributes attributes = new() { LayerIndex = index % layerCount };
            if (archive.Objects.AddPoint(point, attributes) == Guid.Empty)
                throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Failed to add corpus point {index}."));
        }
        return archive;
    }

    // --- [DOCUMENT]

    public static ImmutableArray<int> PopulateLayers(RhinoDoc doc, int count, int depth = 3, string prefix = "BenchLayer", uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(depth);
        DeterministicLcg rng = new(seed);
        ImmutableArray<int>.Builder builder = ImmutableArray.CreateBuilder<int>(count);
        for (int index = 0; index < count; index++) {
            (Color color, rng) = rng.NextColor();
            using Layer layer = new() {
                Name = string.Create(CultureInfo.InvariantCulture, $"{prefix}_{index:D4}"),
                Color = color,
            };
            if (depth > 1 && index % depth is > 0)
                layer.ParentLayerId = doc.Layers[builder[index - 1]].Id;
            int added = doc.Layers.Add(layer);
            if (added < 0)
                throw new InvalidOperationException($"Failed to add deterministic layer '{layer.Name}'.");
            builder.Add(added);
        }
        return builder.MoveToImmutable();
    }

    public static ImmutableArray<int> PopulateBlocks(
        RhinoDoc doc,
        int definitionCount,
        int instancesPerDefinition = 2,
        int objectsPerDefinition = 4,
        string prefix = "BenchBlock",
        uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(definitionCount);
        ArgumentOutOfRangeException.ThrowIfNegative(instancesPerDefinition);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(objectsPerDefinition);
        return new DeterministicLcg(seed)
            .Generate(definitionCount, (rng, defIndex) => {
                (int definitionId, DeterministicLcg afterDef) = AddBlockDefinition(doc, rng, defIndex, objectsPerDefinition, prefix);
                DeterministicLcg afterInstances = PlaceBlockInstances(doc, afterDef, definitionId, defIndex, instancesPerDefinition);
                return (definitionId, afterInstances);
            })
            .Items;
    }

    public static SceneSummary PopulateScene(RhinoDoc doc, SceneSpec spec) {
        ImmutableArray<int> layers = PopulateLayers(doc, spec.LayerCount, depth: 3, seed: spec.Seed);
        (int curveCount, BoundingBox curveBounds) = AddGeometry(
            CreateNurbsCurves(spec.CurveCount, controlPointCount: 64, degree: 3, span: 80d, seed: unchecked(spec.Seed + 1u)),
            layers,
            doc.Objects.AddCurve,
            "curve");
        (int surfaceCount, BoundingBox surfaceBounds) = AddGeometry(
            CreateNurbsSurfaces(spec.SurfaceCount, uCount: 10, vCount: 10, extent: 25d, amplitude: 2.5d, seed: unchecked(spec.Seed + 2u)),
            layers,
            doc.Objects.AddSurface,
            "surface");
        (int brepCount, BoundingBox brepBounds) = AddGeometry(
            CreateBrepBoxes(spec.BrepCount, cellSize: 8d, jitter: 2d, seed: unchecked(spec.Seed + 3u)),
            layers,
            doc.Objects.AddBrep,
            "Brep");

        BoundingBox bounds = BoundingBox.Union(BoundingBox.Union(curveBounds, surfaceBounds), brepBounds);
        int addedObjects = curveCount + surfaceCount + brepCount;

        if (spec.MeshResolution > 0) {
            using Mesh grid = CreateGridMesh(spec.MeshResolution, spec.MeshResolution, extent: 100d, perturbation: 0.75d, seed: unchecked(spec.Seed + 4u));
            bounds.Union(grid.GetBoundingBox(accurate: false));
            using ObjectAttributes attributes = LayerAttributes(layers, addedObjects);
            if (doc.Objects.AddMesh(grid, attributes) == Guid.Empty)
                throw new InvalidOperationException("Failed to add deterministic grid mesh to RhinoDoc.");
            addedObjects++;
        }

        ImmutableArray<int> blocks = PopulateBlocks(doc, spec.BlockDefinitionCount, spec.InstancesPerBlock, objectsPerDefinition: 3, seed: unchecked(spec.Seed + 5u));
        addedObjects += spec.BlockDefinitionCount * spec.InstancesPerBlock;
        BoundingBox documentBounds = doc.Objects.BoundingBox;
        return new SceneSummary(layers.Length, addedObjects, blocks.Length, documentBounds.IsValid ? BoundingBox.Union(bounds, documentBounds) : bounds);
    }

    private static (int DefinitionIndex, DeterministicLcg Next) AddBlockDefinition(RhinoDoc doc, DeterministicLcg rng, int defIndex, int objectCount, string prefix) {
        (ImmutableArray<Brep> boxes, DeterministicLcg next) = rng.Generate(objectCount, (cursor, part) => BuildBrepBox(cursor, part, objectCount, cellSize: 4d, jitter: 0.5d));
        try {
            string name = string.Create(CultureInfo.InvariantCulture, $"{prefix}_{defIndex:D4}");
            int added = doc.InstanceDefinitions.Add(name, "Deterministic benchmark block", Point3d.Origin, boxes);
            return added >= 0
                ? (added, next)
                : throw new InvalidOperationException($"Failed to add deterministic block definition '{name}'.");
        } finally {
            foreach (Brep box in boxes)
                box.Dispose();
        }
    }

    private static DeterministicLcg PlaceBlockInstances(RhinoDoc doc, DeterministicLcg rng, int definitionIndex, int defIndex, int instancesPerDefinition) =>
        rng.Generate(instancesPerDefinition, (cursor, instance) => {
            (Point3d origin, DeterministicLcg s1) = cursor.NextPoint(120d);
            (double angle, DeterministicLcg s2) = s1.NextRange(0d, double.Tau);
            Transform xform = Transform.Translation(origin.X, origin.Y, origin.Z + (defIndex * 2d)) * Transform.Rotation(angle, Vector3d.ZAxis, Point3d.Origin);
            return doc.Objects.AddInstanceObject(definitionIndex, xform) != Guid.Empty
                ? (unit, s2)
                : throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Failed to add block instance {instance} for definition {definitionIndex}."));
        }).Next;

    private static (int Added, BoundingBox Bounds) AddGeometry<T>(
        ImmutableArray<T> items,
        ImmutableArray<int> layers,
        Func<T, ObjectAttributes, Guid> add,
        string kind) where T : GeometryBase {
        BoundingBox bounds = BoundingBox.Empty;
        for (int index = 0; index < items.Length; index++) {
            using T item = items[index];
            using ObjectAttributes attributes = LayerAttributes(layers, index);
            bounds.Union(item.GetBoundingBox(accurate: false));
            if (add(item, attributes) == Guid.Empty)
                throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Failed to add deterministic {kind} {index}."));
        }
        return (items.Length, bounds);
    }

    private static ObjectAttributes LayerAttributes(ImmutableArray<int> layers, int index) =>
        layers.IsEmpty ? new ObjectAttributes() : new ObjectAttributes { LayerIndex = layers[index % layers.Length] };

    private static T RequireGeometry<T>(Func<T?> create, string kind) where T : GeometryBase {
        T? geometry = create();
        if (geometry is { IsValid: true })
            return geometry;
        geometry?.Dispose();
        throw new InvalidOperationException($"Failed to construct deterministic {kind}.");
    }

    private static Vector3d GridOffset(int index, int total, double pitch) {
        int columns = int.Max(1, (int)double.Ceiling(double.Sqrt(total)));
        return new Vector3d(index % columns * pitch, index / columns * pitch, 0d);
    }
}
