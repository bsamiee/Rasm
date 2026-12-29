using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Geometry;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Meshes;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Meshes;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Meshes")]
public class MeshFieldBenchmarks {
    private const double Extent = 512d;
    private const double Slope = 0.25d;

    private RhinoBenchHost.Scope? _scope;
    private IO<Shapes<Curve>>? _contours;
    private Seq<double> _levels;
    private Shapes<Curve>? _cuts;

    [Params(128, 256, 512)]
    public int Divisions { get; init; }

    [Params(16, 64, 256)]
    public int Contours { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(use(() => DeterministicFixtures.CreateGridMesh(Divisions, Divisions, extent: Extent)), (site, cancellation) => {
            ScalarField.Function elevations = new(static point => point.X + Slope * double.Abs(point.Y - Extent / 2d), None);
            MeshField field = RhinoBenchHost.Run(MeshField.Of(site, MeshVertexSpace.Vertex, elevations), cancellation);
            _levels = toSeq(Range(0, Contours)).Map(index => Extent * (0.25d + (index + 1d / 3d) / (2 * Contours))).Strict();
            _contours = field.Levels(ModelGrid.Model, _levels);
            using Shapes<Curve> probe = RhinoBenchHost.Run(_contours, cancellation);
            Validate(probe);
        }, Cancellation).Scope;

    [Benchmark]
    public Shapes<Curve> Levels() => _cuts = DigestValidator.Required(_scope).Run(DigestValidator.Required(_contours));

    [IterationCleanup]
    public void Verify() {
        using Shapes<Curve> cuts = DigestValidator.Required(Interlocked.Exchange(ref _cuts, value: null));
        Validate(cuts);
    }

    [GlobalCleanup]
    public void Release() {
        using Shapes<Curve>? remaining = Interlocked.Exchange(ref _cuts, value: null);
        RhinoBenchHost.CloseSession(ref _scope);
    }

    private void Validate(Shapes<Curve> contours) {
        double length = double.Hypot(Extent, Extent * Slope);
        double tolerance = ModelGrid.Model.Absolute;
        DigestValidator.Require(nameof(Levels), contours.Values.Count == _levels.Count && contours.Values.Zip(contours.Sources).ForAll(row =>
            row.Second is [var level]
            && double.Abs(row.First.GetLength() - length) <= tolerance
            && row.First.TryGetPolyline(out Polyline points) && points.All(point => double.Abs(point.X + Slope * double.Abs(point.Y - Extent / 2d) - _levels[level]) <= tolerance)
            && double.Abs(double.Min(row.First.PointAtStart.Y, row.First.PointAtEnd.Y)) <= tolerance
            && double.Abs(double.Max(row.First.PointAtStart.Y, row.First.PointAtEnd.Y) - Extent) <= tolerance));
    }
}

[BenchmarkCategory("Meshes")]
public class ImplicitMeshBenchmarks {
    private const double Span = 8d;

    private IO<Shapes<Mesh>>? _extract;
    private Shapes<Mesh>? _surface;
    private (int Vertices, int Faces) _expectedCounts;

    [Params(32, 64, 96, 128)]
    public int Resolution { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ScalarField field = new ScalarField.Implicit(static point =>
            DScalar3<double>.Sin(point.X) * DScalar3<double>.Cos(point.Y)
            + DScalar3<double>.Sin(point.Y) * DScalar3<double>.Cos(point.Z)
            + DScalar3<double>.Sin(point.Z) * DScalar3<double>.Cos(point.X));
        Point3d corner = new(Span / 2d, Span / 2d, Span / 2d);
        _extract = new ImplicitMesh(Resolution) { Within = Some(new BoundingBox(-corner, corner)) }.Run(ModelGrid.Model, field);
        using Shapes<Mesh> probe = RhinoBenchHost.Run(_extract, Cancellation);
        _expectedCounts = Validate(probe);
    }

    [Benchmark]
    public Shapes<Mesh> Isosurface() => _surface = RhinoBenchHost.Run(DigestValidator.Required(_extract), Cancellation);

    [IterationCleanup]
    public void Verify() {
        using Shapes<Mesh> result = DigestValidator.Required(Interlocked.Exchange(ref _surface, value: null));
        (int vertices, int faces) = Validate(result);
        DigestValidator.RequireEqual(nameof(Isosurface), _expectedCounts.Vertices, vertices);
        DigestValidator.RequireEqual(nameof(Isosurface), _expectedCounts.Faces, faces);
    }

    [GlobalCleanup]
    public void Release() => Interlocked.Exchange(ref _surface, value: null)?.Dispose();

    private (int Vertices, int Faces) Validate(Shapes<Mesh> result) {
        DigestValidator.Require(nameof(Isosurface), result.Values is [var mesh] && mesh.IsValid && mesh.Faces.Count > 0
            && mesh.Vertices.ToPoint3dArray().All(point =>
                double.Abs(double.Sin(point.X) * double.Cos(point.Y) + double.Sin(point.Y) * double.Cos(point.Z) + double.Sin(point.Z) * double.Cos(point.X)) <= Span / Resolution));
        Mesh extracted = result.Values[0];
        return (extracted.Vertices.Count, extracted.Faces.Count);
    }
}
