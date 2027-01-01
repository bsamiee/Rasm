using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Geometry;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Meshes;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Meshes;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Meshes")]
public class MeshFieldBenchmarks : GeometryBenchmark<Shapes<Curve>> {
    private const double Extent = 512d;
    private const double Slope = 0.25d;

    private Seq<double> _levels;

    [Params(128, 256, 512)]
    public int Divisions { get; init; }

    [Params(16, 64, 256)]
    public int Contours { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ScalarField.Function elevations = new(static point => point.X + Slope * double.Abs(point.Y - Extent / 2d), None);
        _levels = toSeq(Range(0, Contours)).Map(index => Extent * (0.25d + (index + 1d / 3d) / (2 * Contours))).Strict();
        PrepareWork(
            from site in use(() => SceneSpec.CreateGridMesh(Divisions, Divisions, extent: Extent))
            from field in MeshField.Of(site, MeshVertexSpace.Vertex, elevations)
            select field.Levels(ModelGrid.Model, _levels));
    }

    [Benchmark]
    public Shapes<Curve> Levels() => Measure();

    private protected override void Validate(Shapes<Curve> result) {
        double length = double.Hypot(Extent, Extent * Slope);
        double tolerance = ModelGrid.Model.Absolute;
        DigestValidator.Require(nameof(Levels), result.Values.Count == _levels.Count && result.HasSources
            && result.Sources.Flatten().Order().SequenceEqual(Enumerable.Range(0, _levels.Count)) && result.Values.Zip(result.Sources).ForAll(row =>
            row.Second is [var level]
            && double.Abs(row.First.GetLength() - length) <= tolerance
            && row.First.TryGetPolyline(out Polyline points) && points.All(point => double.Abs(point.X + Slope * double.Abs(point.Y - Extent / 2d) - _levels[level]) <= tolerance)
            && double.Abs(double.Min(row.First.PointAtStart.Y, row.First.PointAtEnd.Y)) <= tolerance
            && double.Abs(double.Max(row.First.PointAtStart.Y, row.First.PointAtEnd.Y) - Extent) <= tolerance));
    }
}

[BenchmarkCategory("Meshes")]
public class ImplicitMeshBenchmarks : GeometryBenchmark<Shapes<Mesh>> {
    private const double Span = 8d;

    private (int Vertices, int Faces) _expectedCounts;

    [Params(32, 64, 96, 128)]
    public int Resolution { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ScalarField field = new ScalarField.Implicit(static point =>
            DScalar3<double>.Sin(point.X) * DScalar3<double>.Cos(point.Y)
            + DScalar3<double>.Sin(point.Y) * DScalar3<double>.Cos(point.Z)
            + DScalar3<double>.Sin(point.Z) * DScalar3<double>.Cos(point.X));
        Point3d corner = new(Span / 2d, Span / 2d, Span / 2d);
        Work = new ImplicitMesh(Resolution) { Within = Some(new BoundingBox(-corner, corner)) }.Run(ModelGrid.Model, field);
        using Shapes<Mesh> probe = Run(Work, Cancellation);
        _expectedCounts = Counts(probe);
    }

    [Benchmark]
    public Shapes<Mesh> Isosurface() => Measure(Cancellation);

    private (int Vertices, int Faces) Counts(Shapes<Mesh> result) {
        DigestValidator.Require(nameof(Isosurface), result.Values is [var mesh] && mesh.IsValid && mesh.Faces.Count > 0
            && mesh.Vertices.ToPoint3dArray().All(point =>
                double.Abs(double.Sin(point.X) * double.Cos(point.Y) + double.Sin(point.Y) * double.Cos(point.Z) + double.Sin(point.Z) * double.Cos(point.X)) <= Span / Resolution));
        Mesh extracted = result.Values[0];
        return (extracted.Vertices.Count, extracted.Faces.Count);
    }

    private protected override void Validate(Shapes<Mesh> result) {
        (int vertices, int faces) = Counts(result);
        DigestValidator.RequireEqual(nameof(Isosurface), _expectedCounts.Vertices, vertices);
        DigestValidator.RequireEqual(nameof(Isosurface), _expectedCounts.Faces, faces);
    }
}
