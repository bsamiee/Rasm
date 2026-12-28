using System.Collections.Generic;
using System.Drawing;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Host;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SceneSpec(
    int LayerCount = 12,
    int CurveCount = 100,
    int SurfaceCount = 16,
    int BrepCount = 40,
    int MeshResolution = 40,
    int BlockDefinitionCount = 8,
    int InstancesPerBlock = 2,
    int Seed = 0,
    int ObjectsPerBlock = 3);

public sealed record SceneSummary(int ObjectCount, BoundingBox Bounds);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DeterministicFixtures {

    // --- [GEOMETRY]

    public static NurbsCurve CreateNurbsCurve(int controlPointCount = 200, int degree = 3, double span = 100d, int seed = 0)
        => BuildCurve(new Random(seed), controlPointCount, degree, span, Vector3d.Zero);

    public static Mesh CreateGridMesh(int xCount, int yCount, double extent = 100d, double perturbation = 0d, int seed = 0) {
        Interval range = new(0d, extent);
        return Perturbed(() => Mesh.CreateFromPlane(Plane.WorldXY, range, range, xCount, yCount), new Random(seed), perturbation);
    }

    public static ImmutableArray<Mesh> CreateClosedMeshBoxes(int count, int subdivisions = 4, double cellSize = 10d, double perturbation = 0.25d, int seed = 0) {
        int columns = GridColumns(count);
        (Random sizes, Random offsets) = (new(seed), new(~seed));
        return [.. Enumerable.Range(0, count).Select(index => {
            double size = cellSize * double.Lerp(0.6d, 1d, sizes.NextDouble());
            Point3d corner = Point3d.Origin + GridOffset(index, columns, cellSize * 1.35d);
            return Perturbed(() => Mesh.CreateFromBox(new BoundingBox(corner, corner + new Vector3d(size, size, size)), subdivisions, subdivisions, subdivisions), offsets, perturbation);
        })];
    }

    public static ImmutableArray<BoundingBox> CreateBoundingBoxes(int count, double spread = 500d, double minSize = 1d, double maxSize = 25d, int seed = 0) {
        Random random = new(seed);
        return [.. Enumerable.Range(0, count).Select(_ => {
            Point3d center = Point3d.Origin + Drawn(random, -spread, spread);
            Vector3d half = Drawn(random, minSize, maxSize) / 2d;
            return new BoundingBox(center - half, center + half);
        })];
    }

    // --- [SCENES]

    public static SceneSummary PopulateScene(RhinoDoc doc, SceneSpec spec, CancellationToken cancellationToken = default) {
        const double CurveSpan = 80d;
        const double SurfaceExtent = 25d;
        const double BoxSize = 8d;
        Random Seeded(int kind) => new(unchecked(spec.Seed + kind));

        int[] layers = spec.LayerCount is 0 ? [doc.Layers.CurrentLayerIndex] : AddLayers(doc, Seeded(0), spec.LayerCount);
        using ObjectAttributes attributes = new();
        return Shapes(doc, Seeded(1), spec.CurveCount, CurveSpan * 0.25d, static (random, offset) => BuildCurve(random, 64, 3, CurveSpan, offset))
            .Concat(Shapes(doc, Seeded(2), spec.SurfaceCount, SurfaceExtent * 1.25d, static (random, offset) => BuildSurface(random, SurfaceExtent, offset)))
            .Concat(Shapes(doc, Seeded(3), spec.BrepCount, BoxSize * 1.4d, static (random, offset) => BuildBox(random, offset, BoxSize, 2d)))
            .Concat(Shapes(doc, Seeded(4), int.Min(spec.MeshResolution, 1), 0d,
                (random, _) => CreateGridMesh(spec.MeshResolution, spec.MeshResolution, perturbation: 0.75d, seed: random.Next())))
            .Concat(Instances(doc, Seeded(5), Seeded(6), spec))
            .Aggregate(new SceneSummary(0, BoundingBox.Empty), (placed, piece) => {
                cancellationToken.ThrowIfCancellationRequested();
                attributes.LayerIndex = layers[placed.ObjectCount % layers.Length];
                _ = Conversions.Required(Conversions.Present(piece.Add(attributes)), placed.ObjectCount).ThrowIfFail();
                return new SceneSummary(placed.ObjectCount + 1, BoundingBox.Union(placed.Bounds, piece.Bounds));
            });
    }

    private static int[] AddLayers(RhinoDoc doc, Random random, int count) {
        int[] layers = new int[count];
        for (int index = 0; index < count; index++) {
            using Layer layer = new() {
                Color = Color.FromArgb(random.Next(32, 240), random.Next(32, 240), random.Next(32, 240)),
                ParentLayerId = index % 3 is 0 ? Guid.Empty : doc.Layers[layers[index - 1]].Id,
            };
            layers[index] = Conversions.Required(Conversions.Present(doc.Layers.Add(layer)), index).ThrowIfFail();
        }

        return layers;
    }

    private static IEnumerable<(BoundingBox Bounds, Func<ObjectAttributes, Guid> Add)> Shapes(
        RhinoDoc doc, Random random, int count, double pitch, Func<Random, Vector3d, GeometryBase> build) {
        int columns = GridColumns(count);
        for (int index = 0; index < count; index++) {
            using GeometryBase shape = build(random, GridOffset(index, columns, pitch));
            yield return (shape.GetBoundingBox(accurate: false), attributes => doc.Objects.Add(shape, attributes));
        }
    }

    private static IEnumerable<(BoundingBox Bounds, Func<ObjectAttributes, Guid> Add)> Instances(RhinoDoc doc, Random members, Random placements, SceneSpec spec) {
        int columns = GridColumns(spec.ObjectsPerBlock);
        for (int definition = 0; definition < spec.BlockDefinitionCount; definition++) {
            ImmutableArray<Brep> solids = [.. Enumerable.Range(0, spec.ObjectsPerBlock).Select(index => BuildBox(members, GridOffset(index, columns, 4d * 1.4d), 4d, 0.5d))];
            int block = Conversions.Required(Conversions.Present(
                doc.InstanceDefinitions.Add(doc.InstanceDefinitions.GetUnusedInstanceDefinitionName(), "", Point3d.Origin, solids)), definition).ThrowIfFail();
            ImmutableArray<Point3d> corners = [.. solids.SelectMany(static solid => solid.GetBoundingBox(accurate: false).GetCorners())];
            _ = Calls.Disposed(toSeq(solids));
            for (int instance = 0; instance < spec.InstancesPerBlock; instance++) {
                Transform pose = Transform.Translation(Drawn(placements, -120d, 120d) + definition * 2d * Vector3d.ZAxis)
                    * Transform.Rotation(double.Tau * placements.NextDouble(), Vector3d.ZAxis, Point3d.Origin);
                yield return (new BoundingBox(corners, pose), attributes => doc.Objects.AddInstanceObject(block, pose, attributes));
            }
        }
    }

    // --- [SHAPES]

    private static NurbsCurve BuildCurve(Random random, int count, int degree, double span, Vector3d offset) {
        double step = span / (count - 1);
        ImmutableArray<Point3d> points = [.. Enumerable.Range(0, count).Select(index => {
            double turn = double.Tau * index / (count - 1);
            return new Point3d(index * step, double.Sin(2d * turn) * span * 0.15d, double.Cos(turn) * span * 0.1d) + Drawn(random, -0.35d * step, 0.35d * step) + offset;
        })];
        return NurbsCurve.Create(periodic: false, degree, points) ?? throw new InvalidOperationException(nameof(NurbsCurve.Create));
    }

    private static NurbsSurface BuildSurface(Random random, double extent, Vector3d offset) {
        const int Side = 10;
        ImmutableArray<Point3d> points = [.. Enumerable.Range(0, Side * Side).Select(index => {
            (double u, double v) = (index / Side / (Side - 1d), index % Side / (Side - 1d));
            double noise = double.Lerp(-0.25d, 0.25d, random.NextDouble());
            return new Point3d(u * extent, v * extent, (double.Sin(u * double.Tau) * double.Cos(v * double.Tau) + noise) * 2.5d) + offset;
        })];
        return NurbsSurface.CreateFromPoints(points, Side, Side, 3, 3) ?? throw new InvalidOperationException(nameof(NurbsSurface.CreateFromPoints));
    }

    private static Brep BuildBox(Random random, Vector3d offset, double size, double jitter) {
        Point3d corner = Point3d.Origin + offset + Drawn(random, -jitter, jitter);
        return Brep.CreateFromBox(new BoundingBox(corner, corner + Drawn(random, size * 0.5d, size * 1.1d))) ?? throw new InvalidOperationException(nameof(Brep.CreateFromBox));
    }

    private static Mesh Perturbed(Func<Mesh?> create, Random random, double amplitude) {
        Mesh mesh = create() ?? throw new InvalidOperationException(nameof(Mesh));
        _ = amplitude > 0d && mesh.Vertices.CombineIdentical(ignoreNormals: true, ignoreAdditional: true);
        for (int index = 0; amplitude > 0d && index < mesh.Vertices.Count; index++)
            _ = mesh.Vertices.SetVertex(index, mesh.Vertices.Point3dAt(index) + Drawn(random, -amplitude, amplitude));
        _ = mesh.Compact() && mesh.Normals.ComputeNormals();
        return mesh;
    }

    private static int GridColumns(int count) => (int)double.Ceiling(double.Sqrt(count));

    private static Vector3d GridOffset(int index, int columns, double pitch) => new(index % columns * pitch, index / columns * pitch, 0d);

    private static Vector3d Drawn(Random random, double low, double high) {
        return new(Next(), Next(), Next());

        double Next() => double.Lerp(low, high, random.NextDouble());
    }
}
