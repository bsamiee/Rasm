using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Geometry;
using Rasm.RhinoCommon.Modeling.Meshes;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Meshes;

public enum SurfaceField { Sphere, Gyroid }

[BenchmarkCategory("Meshes")]
public class ImplicitMeshBenchmarks {
    private const double Span = 8d;
    private const double Radius = 2.5d;
    private IO<Shapes<Mesh>>? _extract;
    private Shapes<Mesh>? _surface;

    [Params(32, 64, 96, 128)]
    public int Resolution { get; init; }

    [ParamsAllValues]
    public SurfaceField Field { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ScalarField field = Field switch {
            SurfaceField.Sphere => ScalarField.Ball.Validated(new(0d, 0d, 0d), Radius).ThrowIfFail(),
            SurfaceField.Gyroid => new ScalarField.Level(static point =>
                DScalar3<double>.Sin(point.X) * DScalar3<double>.Cos(point.Y)
                + DScalar3<double>.Sin(point.Y) * DScalar3<double>.Cos(point.Z)
                + DScalar3<double>.Sin(point.Z) * DScalar3<double>.Cos(point.X)),
        };
        Point3d corner = new(Span / 2d, Span / 2d, Span / 2d);
        _extract = new ImplicitMesh(Resolution) { Within = Some(new BoundingBox(-corner, corner)) }.Run(ModelingFixtures.Tolerances, field);
    }

    [Benchmark]
    public Shapes<Mesh> Isosurface() => _surface = RhinoBenchHost.Run(DigestValidator.Required(_extract));

    [IterationCleanup]
    public void Verify() {
        using Shapes<Mesh> result = DigestValidator.Required(_surface);
        DigestValidator.Require(nameof(Isosurface), result.Values is [var mesh] && mesh.IsValid && mesh.Faces.Count > 0
            && mesh.Vertices.ToPoint3dArray().All(point => double.Abs(Field switch {
                SurfaceField.Sphere => point.DistanceTo(Point3d.Origin) - Radius,
                SurfaceField.Gyroid => double.Sin(point.X) * double.Cos(point.Y) + double.Sin(point.Y) * double.Cos(point.Z) + double.Sin(point.Z) * double.Cos(point.X),
            }) <= Span / Resolution));
    }
}
