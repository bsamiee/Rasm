using System.Collections.Generic;
using System.Drawing;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Host;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SceneSpec(
    int LayerCount = 12,
    int CurveCount = 100,
    int SurfaceCount = 16,
    int BrepCount = 40,
    int MeshResolution = 40,
    int BlockDefinitionCount = 8,
    int InstancesPerBlock = 2,
    int Seed = 0,
    int ObjectsPerBlock = 3) {
    public double CurveSpan { get; init; } = 80d;
    public double SurfaceExtent { get; init; } = 25d;
    public int SurfaceResolution { get; init; } = 10;
    public double BoxSize { get; init; } = 8d;

    // --- [GEOMETRY]

    public static NurbsCurve CreateNurbsCurve(int controlPointCount = 200, int degree = 3, double span = 100d, int seed = 0)
        => BuildCurve(new Random(seed), controlPointCount, degree, span, Vector3d.Zero);

    public static Mesh CreateGridMesh(int xCount, int yCount, double extent = 100d, double perturbation = 0d, int seed = 0) {
        Interval range = new(0d, extent);
        return Perturbed(Mesh.CreateFromPlane(Plane.WorldXY, range, range, xCount, yCount), new Random(seed), perturbation);
    }

    public static IO<Seq<Mesh>> CreateClosedMeshBoxes(int count, int subdivisions = 4, double cellSize = 10d, double perturbation = 0.25d, int seed = 0)
        => IO.lift(() => (Sizes: new Random(seed), Offsets: new Random(~seed))).Bind(random => Grid(count, cellSize * 1.35d).MapM(offset => use(() => {
            double size = cellSize * double.Lerp(0.6d, 1d, random.Sizes.NextDouble());
            Point3d corner = Point3d.Origin + offset;
            return Perturbed(Mesh.CreateFromBox(new BoundingBox(corner, corner + new Vector3d(size, size, size)), subdivisions, subdivisions, subdivisions), random.Offsets, perturbation);
        })));

    public static Seq<BoundingBox> CreateBoundingBoxes(int count, double spread = 500d, double minSize = 1d, double maxSize = 25d, int seed = 0) {
        Random random = new(seed);
        return [.. Enumerable.Range(0, count).Select(_ => {
            Point3d center = Point3d.Origin + Drawn(random, -spread, spread);
            Vector3d half = Drawn(random, minSize, maxSize) / 2d;
            return new BoundingBox(center - half, center + half);
        })];
    }

    // --- [SCENES]

    public (int ObjectCount, BoundingBox Bounds) Populate(RhinoDoc doc, CancellationToken cancellationToken) {
        Random Seeded(int kind) => new(unchecked(Seed + kind));

        Random colors = Seeded(0);
        Seq<int> layers = LayerCount is 0 ? [doc.Layers.CurrentLayerIndex] : toSeq(Range(0, LayerCount)).Scan(0, (parent, index) => {
            using Layer layer = new() {
                Color = Color.FromArgb(colors.Next(32, 240), colors.Next(32, 240), colors.Next(32, 240)),
                ParentLayerId = index % 3 is 0 ? Guid.Empty : doc.Layers[parent].Id,
            };
            return Conversions.Required(Conversions.Present(doc.Layers.Add(layer)), index).ThrowIfFail();
        }).Tail.Strict();
        using ObjectAttributes attributes = new();
        return Shapes(doc, Seeded(1), Grid(CurveCount, CurveSpan * 0.25d), (random, offset) => BuildCurve(random, 64, 3, CurveSpan, offset))
            .Concat(Shapes(doc, Seeded(2), Grid(SurfaceCount, SurfaceExtent * 1.25d), BuildSurface))
            .Concat(Shapes(doc, Seeded(3), Grid(BrepCount, BoxSize * 1.4d), (random, offset) => BuildBox(random, offset, BoxSize, BoxSize / 4d)))
            .Concat(Shapes(doc, Seeded(4), MeshResolution > 0 ? [Vector3d.Zero] : [], (random, _) => CreateGridMesh(MeshResolution, MeshResolution, perturbation: 0.75d, seed: random.Next())))
            .Concat(Instances(doc, Seeded(5), Seeded(6), cancellationToken))
            .Aggregate((ObjectCount: 0, Bounds: BoundingBox.Empty), (placed, piece) => {
                cancellationToken.ThrowIfCancellationRequested();
                attributes.LayerIndex = layers[placed.ObjectCount % layers.Count];
                _ = Conversions.Required(Conversions.Present(piece.Add(attributes)), placed.ObjectCount).ThrowIfFail();
                return (placed.ObjectCount + 1, BoundingBox.Union(placed.Bounds, piece.Bounds));
            });
    }

    private static IEnumerable<(BoundingBox Bounds, Func<ObjectAttributes, Guid> Add)> Shapes(
        RhinoDoc doc, Random random, IEnumerable<Vector3d> offsets, Func<Random, Vector3d, GeometryBase> build) {
        foreach (Vector3d offset in offsets) {
            using GeometryBase shape = build(random, offset);
            yield return (shape.GetBoundingBox(accurate: false), attributes => doc.Objects.Add(shape, attributes));
        }
    }

    private IEnumerable<(BoundingBox Bounds, Func<ObjectAttributes, Guid> Add)> Instances(RhinoDoc doc, Random members, Random placements, CancellationToken cancellationToken) {
        double size = BoxSize / 2d;
        ImmutableArray<Vector3d> offsets = [.. Grid(ObjectsPerBlock, size * 1.4d)];
        foreach (int definition in Enumerable.Range(0, BlockDefinitionCount)) {
            using EnvIO scope = EnvIO.New(token: cancellationToken);
            Seq<Brep> solids = offsets.MapM(offset => use(() => BuildBox(members, offset, size, size / 8d))).Run(scope);
            int block = Conversions.Required(Conversions.Present(
                doc.InstanceDefinitions.Add(doc.InstanceDefinitions.GetUnusedInstanceDefinitionName(), "", Point3d.Origin, solids)), definition).ThrowIfFail();
            ImmutableArray<Point3d> corners = [.. solids.AsIterable().SelectMany(static solid => solid.GetBoundingBox(accurate: false).GetCorners())];
            for (int instance = 0; instance < InstancesPerBlock; instance++) {
                Transform pose = Transform.Translation(Drawn(placements, -120d, 120d) + definition * (size / 2d) * Vector3d.ZAxis)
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

    private NurbsSurface BuildSurface(Random random, Vector3d offset) {
        ImmutableArray<Point3d> points = [.. Enumerable.Range(0, SurfaceResolution * SurfaceResolution).Select(index => {
            (int x, int y) = int.DivRem(index, SurfaceResolution);
            (double u, double v) = (x / (SurfaceResolution - 1d), y / (SurfaceResolution - 1d));
            double noise = double.Lerp(-0.25d, 0.25d, random.NextDouble());
            return new Point3d(u * SurfaceExtent, v * SurfaceExtent, (double.Sin(u * double.Tau) * double.Cos(v * double.Tau) + noise) * (SurfaceExtent / 10d)) + offset;
        })];
        return NurbsSurface.CreateFromPoints(points, SurfaceResolution, SurfaceResolution, 3, 3) ?? throw new InvalidOperationException(nameof(NurbsSurface.CreateFromPoints));
    }

    private static Brep BuildBox(Random random, Vector3d offset, double size, double jitter) {
        Point3d corner = Point3d.Origin + offset + Drawn(random, -jitter, jitter);
        return Brep.CreateFromBox(new BoundingBox(corner, corner + Drawn(random, size * 0.5d, size * 1.1d))) ?? throw new InvalidOperationException(nameof(Brep.CreateFromBox));
    }

    private static Mesh Perturbed(Mesh? created, Random random, double amplitude) {
        Mesh mesh = created ?? throw new InvalidOperationException(nameof(Mesh));
        _ = amplitude > 0d && mesh.Vertices.CombineIdentical(ignoreNormals: true, ignoreAdditional: true);
        for (int index = 0; amplitude > 0d && index < mesh.Vertices.Count; index++)
            _ = mesh.Vertices.SetVertex(index, mesh.Vertices.Point3dAt(index) + Drawn(random, -amplitude, amplitude));
        _ = mesh.Compact() && mesh.Normals.ComputeNormals();
        return mesh;
    }

    private static IEnumerable<Vector3d> Grid(int count, double pitch) {
        int columns = (int)double.Ceiling(double.Sqrt(count));
        return Enumerable.Range(0, count).Select(index => {
            (int row, int column) = int.DivRem(index, columns);
            return new Vector3d(column * pitch, row * pitch, 0d);
        });
    }

    private static Vector3d Drawn(Random random, double low, double high) {
        return new(Next(), Next(), Next());

        double Next() => double.Lerp(low, high, random.NextDouble());
    }
}
