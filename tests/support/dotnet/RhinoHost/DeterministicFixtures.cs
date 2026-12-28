using System.Collections.Generic;
using System.Drawing;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Host;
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
    uint Seed = DeterministicLcg.DefaultSeed,
    int ObjectsPerBlock = 3);

public sealed record SceneSummary(int ObjectCount, BoundingBox Bounds);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DeterministicFixtures {

    // --- [GEOMETRY]

    public static NurbsCurve CreateNurbsCurve(int controlPointCount = 200, int degree = 3, double span = 100d, uint seed = DeterministicLcg.DefaultSeed)
        => BuildCurve(new DeterministicLcg(seed), controlPointCount, degree, span, Vector3d.Zero).Shape;

    public static Mesh CreateGridMesh(int xCount, int yCount, double extent = 100d, double perturbation = 0d, uint seed = DeterministicLcg.DefaultSeed) {
        Interval range = new(0d, extent);
        return Perturbed(Mesh.CreateFromPlane(Plane.WorldXY, range, range, xCount, yCount), new DeterministicLcg(seed), perturbation);
    }

    public static ImmutableArray<Mesh> CreateClosedMeshBoxes(
        int count, int subdivisions = 4, double cellSize = 10d, double perturbation = 0.25d, uint seed = DeterministicLcg.DefaultSeed) {
        int columns = GridColumns(count);
        return new DeterministicLcg(seed).Generate(count, (rng, index) => {
            (double size, DeterministicLcg next) = rng.NextRange(cellSize * 0.6d, cellSize);
            Point3d corner = Point3d.Origin + GridOffset(index, columns, cellSize * 1.35d);
            BoundingBox bounds = new(corner, corner + new Vector3d(size, size, size));
            return (Perturbed(Mesh.CreateFromBox(bounds, subdivisions, subdivisions, subdivisions), new DeterministicLcg(~next.State), perturbation), next);
        }).Items;
    }

    public static ImmutableArray<BoundingBox> CreateBoundingBoxes(
        int count, double spread = 500d, double minSize = 1d, double maxSize = 25d, uint seed = DeterministicLcg.DefaultSeed)
        => new DeterministicLcg(seed).Generate(count, (rng, _) => {
            (Vector3d center, DeterministicLcg centered) = SampleVector(rng, -spread, spread);
            (Vector3d size, DeterministicLcg next) = SampleVector(centered, minSize, maxSize);
            return (new BoundingBox(Point3d.Origin + center - size * 0.5d, Point3d.Origin + center + size * 0.5d), next);
        }).Items;

    // --- [SCENES]

    public static SceneSummary PopulateScene(RhinoDoc doc, SceneSpec spec, CancellationToken cancellationToken = default) {
        const double CurveSpan = 80d;
        const double SurfaceExtent = 25d;
        const double BoxSize = 8d;
        DeterministicLcg Seeded(uint kind) => new(unchecked(spec.Seed + kind));

        int[] layers = spec.LayerCount is 0 ? [doc.Layers.CurrentLayerIndex] : AddLayers(doc, Seeded(0u), spec.LayerCount);
        using ObjectAttributes attributes = new();
        return Shapes(doc, Seeded(1u), spec.CurveCount, CurveSpan * 0.25d, static (rng, offset) => BuildCurve(rng, 64, 3, CurveSpan, offset))
            .Concat(Shapes(doc, Seeded(2u), spec.SurfaceCount, SurfaceExtent * 1.25d, static (rng, offset) => BuildSurface(rng, SurfaceExtent, offset)))
            .Concat(Shapes(doc, Seeded(3u), spec.BrepCount, BoxSize * 1.4d, static (rng, offset) => BuildBox(rng, offset, BoxSize, 2d)))
            .Concat(Shapes(doc, Seeded(4u), int.Min(spec.MeshResolution, 1), 0d,
                (rng, _) => (CreateGridMesh(spec.MeshResolution, spec.MeshResolution, perturbation: 0.75d, seed: rng.State), rng)))
            .Concat(Instances(doc, Seeded(5u), Seeded(6u), spec))
            .Aggregate(new SceneSummary(0, BoundingBox.Empty), (placed, piece) => {
                cancellationToken.ThrowIfCancellationRequested();
                attributes.LayerIndex = layers[placed.ObjectCount % layers.Length];
                _ = Conversions.Required(Conversions.Present(piece.Add(attributes)), placed.ObjectCount).ThrowIfFail();
                return new SceneSummary(placed.ObjectCount + 1, BoundingBox.Union(placed.Bounds, piece.Bounds));
            });
    }

    private static int[] AddLayers(RhinoDoc doc, DeterministicLcg seed, int count) {
        int[] layers = new int[count];
        _ = seed.Generate(layers.AsSpan(), (rng, index) => {
            (Color color, DeterministicLcg next) = rng.NextTriple(32d, 240d, static (red, green, blue) => Color.FromArgb((int)red, (int)green, (int)blue));
            using Layer layer = new() { Color = color, ParentLayerId = index % 3 is 0 ? Guid.Empty : doc.Layers[layers[index - 1]].Id };
            return (Conversions.Required(Conversions.Present(doc.Layers.Add(layer)), index).ThrowIfFail(), next);
        });
        return layers;
    }

    private static IEnumerable<(BoundingBox Bounds, Func<ObjectAttributes, Guid> Add)> Shapes(
        RhinoDoc doc, DeterministicLcg seed, int count, double pitch, Func<DeterministicLcg, Vector3d, (GeometryBase Shape, DeterministicLcg Next)> build) {
        int columns = GridColumns(count);
        DeterministicLcg cursor = seed;
        for (int index = 0; index < count; index++) {
            (GeometryBase shape, cursor) = build(cursor, GridOffset(index, columns, pitch));
            using (shape)
                yield return (shape.GetBoundingBox(accurate: false), attributes => doc.Objects.Add(shape, attributes));
        }
    }

    private static IEnumerable<(BoundingBox Bounds, Func<ObjectAttributes, Guid> Add)> Instances(
        RhinoDoc doc, DeterministicLcg memberSeed, DeterministicLcg placementSeed, SceneSpec spec) {
        int columns = GridColumns(spec.ObjectsPerBlock);
        DeterministicLcg members = memberSeed;
        DeterministicLcg placements = placementSeed;
        for (int definition = 0; definition < spec.BlockDefinitionCount; definition++) {
            (ImmutableArray<Brep> solids, members) = members.Generate(spec.ObjectsPerBlock,
                (rng, index) => BuildBox(rng, GridOffset(index, columns, 4d * 1.4d), 4d, 0.5d));
            int block = Conversions.Required(Conversions.Present(
                doc.InstanceDefinitions.Add(doc.InstanceDefinitions.GetUnusedInstanceDefinitionName(), "", Point3d.Origin, solids)), definition).ThrowIfFail();
            ImmutableArray<Point3d> corners = [.. solids.SelectMany(static solid => solid.GetBoundingBox(accurate: false).GetCorners())];
            _ = Calls.Disposed(toSeq(solids));
            for (int instance = 0; instance < spec.InstancesPerBlock; instance++) {
                (Vector3d origin, DeterministicLcg located) = SampleVector(placements, -120d, 120d);
                (double angle, placements) = located.NextRange(0d, double.Tau);
                Transform pose = Transform.Translation(origin + definition * 2d * Vector3d.ZAxis) * Transform.Rotation(angle, Vector3d.ZAxis, Point3d.Origin);
                yield return (new BoundingBox(corners, pose), attributes => doc.Objects.AddInstanceObject(block, pose, attributes));
            }
        }
    }

    // --- [SHAPES]

    private static (NurbsCurve Shape, DeterministicLcg Next) BuildCurve(DeterministicLcg rng, int count, int degree, double span, Vector3d offset) {
        double step = span / (count - 1);
        (ImmutableArray<Point3d> points, DeterministicLcg next) = rng.Generate(count, (cursor, index) => {
            double turn = double.Tau * index / (count - 1);
            (Vector3d jitter, DeterministicLcg after) = SampleVector(cursor, -0.35d * step, 0.35d * step);
            return (new Point3d(index * step, double.Sin(2d * turn) * span * 0.15d, double.Cos(turn) * span * 0.1d) + jitter + offset, after);
        });
        return (Conversions.Required(NurbsCurve.Create(periodic: false, degree, points)).ThrowIfFail(), next);
    }

    private static (NurbsSurface Shape, DeterministicLcg Next) BuildSurface(DeterministicLcg rng, double extent, Vector3d offset) {
        const int Side = 10;
        (ImmutableArray<Point3d> points, DeterministicLcg next) = rng.Generate(Side * Side, (cursor, index) => {
            (double u, double v) = (index / Side / (Side - 1d), index % Side / (Side - 1d));
            (double noise, DeterministicLcg after) = cursor.NextRange(-0.25d, 0.25d);
            return (new Point3d(u * extent, v * extent, (double.Sin(u * double.Tau) * double.Cos(v * double.Tau) + noise) * 2.5d) + offset, after);
        });
        return (Conversions.Required(NurbsSurface.CreateFromPoints(points, Side, Side, 3, 3)).ThrowIfFail(), next);
    }

    private static (Brep Shape, DeterministicLcg Next) BuildBox(DeterministicLcg rng, Vector3d offset, double size, double jitter) {
        (Vector3d shift, DeterministicLcg located) = SampleVector(rng, -jitter, jitter);
        (Vector3d span, DeterministicLcg next) = SampleVector(located, size * 0.5d, size * 1.1d);
        Point3d corner = Point3d.Origin + offset + shift;
        return (Conversions.Required(Brep.CreateFromBox(new BoundingBox(corner, corner + span))).ThrowIfFail(), next);
    }

    private static Mesh Perturbed(Mesh? created, DeterministicLcg rng, double amplitude) {
        Mesh mesh = Conversions.Required(created).ThrowIfFail();
        _ = amplitude > 0d && mesh.Vertices.CombineIdentical(ignoreNormals: true, ignoreAdditional: true);
        ImmutableArray<Vector3d> offsets = rng.Generate(amplitude > 0d ? mesh.Vertices.Count : 0, (cursor, _) => SampleVector(cursor, -amplitude, amplitude)).Items;
        foreach ((int index, Vector3d offset) in offsets.Index())
            _ = mesh.Vertices.SetVertex(index, mesh.Vertices.Point3dAt(index) + offset);
        _ = mesh.Compact() && mesh.Normals.ComputeNormals();
        return mesh;
    }

    private static int GridColumns(int count) => (int)double.Ceiling(double.Sqrt(count));

    private static Vector3d GridOffset(int index, int columns, double pitch) => new(index % columns * pitch, index / columns * pitch, 0d);

    private static (Vector3d Value, DeterministicLcg Next) SampleVector(DeterministicLcg rng, double min, double max)
        => rng.NextTriple(min, max, static (x, y, z) => new Vector3d(x, y, z));
}
