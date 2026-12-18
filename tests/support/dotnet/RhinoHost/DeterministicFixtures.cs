using System.Drawing;
using System.Globalization;
using Rasm.Benchmarking;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Host;

public sealed record SceneSpec(
    int LayerCount = 12,
    int CurveCount = 100,
    int SurfaceCount = 16,
    int BrepCount = 40,
    int MeshResolution = 40,
    int BlockDefinitionCount = 8,
    int InstancesPerBlock = 2,
    uint Seed = DeterministicLcg.DefaultSeed);

public sealed record SceneSummary(int ObjectCount, BoundingBox Bounds);

public static class DeterministicFixtures {
    extension(DeterministicLcg rng) {
        public (Point3d Value, DeterministicLcg Next) NextPoint(double span) => rng.NextTriple(-span, span, static (x, y, z) => new Point3d(x, y, z));

        public (Vector3d Value, DeterministicLcg Next) NextVector(double amplitude)
            => rng.NextTriple(-1d, 1d, (x, y, z) => new Vector3d(x * amplitude, y * amplitude, z * amplitude));
    }

    public static NurbsCurve CreateNurbsCurve(int controlPointCount = 200, int degree = 3, double span = 100d, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfLessThan(degree, 1);
        ArgumentOutOfRangeException.ThrowIfLessThan(controlPointCount, degree + 1);
        return BuildCurve(new DeterministicLcg(seed), controlPointCount, degree, span, Vector3d.Zero).Curve;
    }

    private static (NurbsCurve Curve, DeterministicLcg Next) BuildCurve(DeterministicLcg rng, int controlPointCount, int degree, double span, Vector3d offset) {
        double step = span / (controlPointCount - 1);
        double jitter = step * 0.35d;
        (ImmutableArray<Point3d> points, DeterministicLcg next) = rng.Generate(controlPointCount, (cursor, index) => {
            double t = index / (double)(controlPointCount - 1);
            return cursor.NextTriple(-jitter, jitter, (x, y, z) => new Point3d(
                index * step + x + offset.X,
                double.Sin(t * double.Tau * 2d) * (span * 0.15d) + y + offset.Y,
                double.Cos(t * double.Tau) * (span * 0.1d) + z + offset.Z));
        });
        return (RequireGeometry(NurbsCurve.Create(periodic: false, degree, points)), next);
    }

    private static (Brep Brep, DeterministicLcg Next) BuildBrepBox(DeterministicLcg rng, int index, int count, double cellSize, double jitter) {
        Vector3d origin = GridOffset(index, count, cellSize * 1.4d);
        (Point3d corner, DeterministicLcg after) = rng.NextPoint(jitter);
        Point3d min = corner + origin;
        return after.NextTriple(cellSize * 0.5d, cellSize * 1.1d,
            (x, y, z) => RequireGeometry(Brep.CreateFromBox(new BoundingBox(min, min + new Vector3d(x, y, z)))));
    }

    public static Mesh CreateGridMesh(int xCount, int yCount, double extent = 100d, double perturbation = 0d, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(xCount);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(yCount);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(extent);
        Interval range = new(0d, extent);
        return PreparedMesh(() => Mesh.CreateFromPlane(Plane.WorldXY, range, range, xCount, yCount), new DeterministicLcg(seed), perturbation).Mesh;
    }

    public static ImmutableArray<Mesh> CreateClosedMeshBoxes(
        int count, int subdivisions = 4, double cellSize = 10d, double perturbation = 0.25d, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(subdivisions);
        return new DeterministicLcg(seed)
            .Generate(count, (rng, index) => {
                Vector3d origin = GridOffset(index, count, cellSize * 1.35d);
                (double scale, DeterministicLcg next) = rng.NextRange(cellSize * 0.6d, cellSize);
                BoundingBox bounds = new(new Point3d(origin.X, origin.Y, origin.Z), new Point3d(origin.X + scale, origin.Y + scale, origin.Z + scale));
                return PreparedMesh(() => Mesh.CreateFromBox(bounds, subdivisions, subdivisions, subdivisions), next, perturbation);
            })
            .Items;
    }

    private static (Mesh Mesh, DeterministicLcg Next) PreparedMesh(Func<Mesh?> create, DeterministicLcg rng, double amplitude) {
        Mesh mesh = RequireGeometry(create());
        try {
            DeterministicLcg next = amplitude > 0d ? PerturbMesh(mesh, rng, amplitude) : rng;
            return mesh.Normals.ComputeNormals() && mesh.Compact()
                ? (mesh, next)
                : throw new InvalidOperationException("Rhino could not finish the fixture mesh.");
        } catch {
            mesh.Dispose();
            throw;
        }
    }

    private static DeterministicLcg PerturbMesh(Mesh mesh, DeterministicLcg rng, double amplitude)
        => Enumerable.Range(0, mesh.Vertices.Count).Aggregate(rng, (cursor, index) => {
            Point3d point = mesh.Vertices.Point3dAt(index);
            (Vector3d delta, DeterministicLcg next) = cursor.NextVector(amplitude);
            return mesh.Vertices.SetVertex(index, point + delta)
                ? next
                : throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Failed to perturb grid vertex {index}."));
        });

    public static ImmutableArray<BoundingBox> CreateBoundingBoxes(
        int count, double spread = 500d, double minSize = 1d, double maxSize = 25d, uint seed = DeterministicLcg.DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegative(count);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(minSize);
        ArgumentOutOfRangeException.ThrowIfLessThan(maxSize, minSize);
        return new DeterministicLcg(seed)
            .Generate(count, (rng, _) => {
                (Point3d center, DeterministicLcg s1) = rng.NextPoint(spread);
                return s1.NextTriple(minSize, maxSize, (x, y, z) => {
                    Vector3d half = new(x * 0.5d, y * 0.5d, z * 0.5d);
                    return new BoundingBox(center - half, center + half);
                });
            })
            .Items;
    }

    public static SceneSummary PopulateScene(RhinoDoc doc, SceneSpec spec) {
        ArgumentOutOfRangeException.ThrowIfNegative(spec.MeshResolution, nameof(spec));
        ArgumentOutOfRangeException.ThrowIfNegative(spec.InstancesPerBlock, nameof(spec));
        const double CurveSpan = 80d;
        const double SurfaceExtent = 25d;
        const int Side = 10;
        const int Parts = 3;
        (DeterministicLcg Rng, Seq<int> Layers, Guid Parent) start = (new DeterministicLcg(spec.Seed), [], Guid.Empty);
        Seq<int> layers = Enumerable.Range(0, spec.LayerCount).Aggregate(start, (state, index) => {
            (int r, DeterministicLcg red) = state.Rng.NextInt(32, 240);
            (int g, DeterministicLcg green) = red.NextInt(32, 240);
            (int b, DeterministicLcg next) = green.NextInt(32, 240);
            using Layer layer = new() {
                Name = string.Create(CultureInfo.InvariantCulture, $"Layer_{index:D4}"),
                Color = Color.FromArgb(r, g, b),
                ParentLayerId = index % 3 is 0 ? Guid.Empty : state.Parent,
            };
            int added = doc.Layers.Add(layer);
            return added >= 0 ? (next, state.Layers.Add(added), doc.Layers[added].Id)
                : throw new InvalidOperationException($"Failed to add layer '{layer.Name}'.");
        }).Layers;

        BoundingBox Added<T>(BoundingBox bounds, int count, uint seed, Func<DeterministicLcg, int, (T Item, DeterministicLcg Next)> create,
            Func<T, ObjectAttributes, Guid> add, int firstObject = 0) where T : GeometryBase
            => Enumerable.Range(0, count).Aggregate((Rng: new DeterministicLcg(seed), Bounds: bounds), (state, index) => {
                (T item, DeterministicLcg next) = create(state.Rng, index);
                using (item) {
                    using ObjectAttributes attributes = layers.IsEmpty ? new() : new() { LayerIndex = layers[(firstObject + index) % layers.Count] };
                    return add(item, attributes) != Guid.Empty
                        ? (next, BoundingBox.Union(state.Bounds, item.GetBoundingBox(accurate: false)))
                        : throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Rhino declined fixture {typeof(T).Name} {index}."));
                }
            }).Bounds;

        BoundingBox curves = Added<NurbsCurve>(BoundingBox.Empty, spec.CurveCount, unchecked(spec.Seed + 1u),
            (cursor, index) => BuildCurve(cursor, 64, 3, CurveSpan, GridOffset(index, spec.CurveCount, CurveSpan * 0.25d)), doc.Objects.AddCurve);
        BoundingBox surfaces = Added<NurbsSurface>(curves, spec.SurfaceCount, unchecked(spec.Seed + 2u), (cursor, index) => {
            Vector3d offset = GridOffset(index, spec.SurfaceCount, SurfaceExtent * 1.25d);
            (ImmutableArray<Point3d> points, DeterministicLcg next) = cursor.Generate(Side * Side, (state, at) => {
                double u = at / Side / (double)(Side - 1);
                double v = at % Side / (double)(Side - 1);
                (double noise, DeterministicLcg after) = state.NextSigned();
                double z = (double.Sin(u * double.Tau) * double.Cos(v * double.Tau) + noise * 0.25d) * 2.5d;
                return (new Point3d(u * SurfaceExtent, v * SurfaceExtent, z) + offset, after);
            });
            return (RequireGeometry(NurbsSurface.CreateFromPoints(points, Side, Side, 3, 3)), next);
        }, doc.Objects.AddSurface);
        BoundingBox solids = Added<Brep>(surfaces, spec.BrepCount, unchecked(spec.Seed + 3u),
            (cursor, index) => BuildBrepBox(cursor, index, spec.BrepCount, 8d, 2d), doc.Objects.AddBrep);
        int direct = spec.CurveCount + spec.SurfaceCount + spec.BrepCount;
        int grids = spec.MeshResolution > 0 ? 1 : 0;
        BoundingBox bounds = Added<Mesh>(solids, grids, unchecked(spec.Seed + 4u),
            (cursor, _) => (CreateGridMesh(spec.MeshResolution, spec.MeshResolution, perturbation: 0.75d, seed: cursor.State), cursor), doc.Objects.AddMesh, direct);

        _ = Enumerable.Range(0, spec.BlockDefinitionCount).Aggregate(new DeterministicLcg(unchecked(spec.Seed + 5u)), (cursor, definition) => {
            (ImmutableArray<Brep> boxes, DeterministicLcg shaped) = cursor.Generate(Parts, static (state, part) => BuildBrepBox(state, part, Parts, 4d, 0.5d));
            (ImmutableArray<Transform> poses, DeterministicLcg next) = shaped.Generate(spec.InstancesPerBlock, (state, _) => {
                (Point3d origin, DeterministicLcg point) = state.NextPoint(120d);
                (double angle, DeterministicLcg after) = point.NextRange(0d, double.Tau);
                return (Transform.Translation(origin.X, origin.Y, origin.Z + definition * 2d) * Transform.Rotation(angle, Vector3d.ZAxis, Point3d.Origin), after);
            });
            string name = string.Create(CultureInfo.InvariantCulture, $"Block_{definition:D4}");
            try {
                int id = doc.InstanceDefinitions.Add(name, "", Point3d.Origin, boxes) is var added and >= 0
                    ? added
                    : throw new InvalidOperationException($"Failed to add block '{name}'.");
                return poses.All(pose => doc.Objects.AddInstanceObject(id, pose) != Guid.Empty)
                    ? next
                    : throw new InvalidOperationException($"Failed to add an instance of '{name}'.");
            } finally {
                toSeq(boxes).Iter(static box => box.Dispose());
            }
        });
        BoundingBox document = doc.Objects.BoundingBox;
        return new SceneSummary(direct + grids + spec.BlockDefinitionCount * spec.InstancesPerBlock, document.IsValid ? BoundingBox.Union(bounds, document) : bounds);
    }

    private static T RequireGeometry<T>(T? geometry) where T : GeometryBase {
        try {
            return geometry is { IsValid: true } ? geometry : throw new InvalidOperationException($"Failed to construct {typeof(T).Name}.");
        } catch {
            geometry?.Dispose();
            throw;
        }
    }

    private static Vector3d GridOffset(int index, int total, double pitch) {
        int columns = int.Max(1, (int)double.Ceiling(double.Sqrt(total)));
        return new Vector3d(index % columns * pitch, index / columns * pitch, 0d);
    }
}
