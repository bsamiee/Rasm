using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Geometry.Fields;
using Rasm.RhinoCommon.Modeling.Meshes;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Meshes;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        ScalarField field = new ScalarField.Level(static point =>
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
