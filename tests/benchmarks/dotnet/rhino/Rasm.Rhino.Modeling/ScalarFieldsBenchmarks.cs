using System.Collections.Generic;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using HyperJet;
using Rasm.Geometry;

namespace Rasm.Rhino.Modeling.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ScalarFieldsCase(string Name, int Resolution, ScalarField Field) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class ScalarFieldsBenchmarks {
    private const int RootFindingSteps = 4;
    private static readonly BoundingBox s_domain = new(new Point3d(-4d, -4d, -4d), new Point3d(4d, 4d, 4d));
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public ScalarFieldsCase Case { get; init; } = Cases().First();

    public static IEnumerable<ScalarFieldsCase> Cases() =>
        from field in new[] { (Label: "gyroid", Value: Gyroid()), (Label: "csg", Value: Composite()) }
        from resolution in new[] { 32, 128 }
        select new ScalarFieldsCase($"{field.Label}-{resolution}", resolution, field.Value);

    [GlobalSetup]
    public void Prepare() => _expected = DigestValidator.RequireNonZeroDigest(Case.Name, Isosurface());

    [Benchmark]
    public ulong Isosurface() {
        using Mesh mesh = RhinoBenchHost.Run(ScalarFields.Isosurface(Case.Field, Case.Resolution, RootFindingSteps, Some(s_domain)));
        return DigestValidator.HashSpan<int>([mesh.Vertices.Count, mesh.Faces.Count]);
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Case.Name, _expected, Isosurface());

    private static ScalarField Gyroid() =>
        new ScalarField.Level(static p =>
            (DScalar3<double>.Sin(p.X) * DScalar3<double>.Cos(p.Y))
            + (DScalar3<double>.Sin(p.Y) * DScalar3<double>.Cos(p.Z))
            + (DScalar3<double>.Sin(p.Z) * DScalar3<double>.Cos(p.X)));

    private static ScalarField Composite() {
        ScalarField.Ball core = ScalarField.Ball.Validated(new(0d, 0d, 0d), 2.5d).ThrowIfFail();
        ScalarField.Box frame = new(Bounds.Validated(new(-2d, -2d, -2d), new(2d, 2d, 2d)).ThrowIfFail());
        ScalarField.Blend blended = ScalarField.Blend.Validated(core, frame, 0.35d).ThrowIfFail();
        ScalarField.HalfSpace cut = ScalarField.HalfSpace.Validated(new(0d, 0d, 1.2d), new(0.2d, 0.1d, 1d)).ThrowIfFail();
        ScalarField.Shell shell = new(new ScalarField.Difference(blended, cut), ScalarField.Uniform.Validated(0.25d).ThrowIfFail());
        AffineMap transform = AffineMap.Validated(new(1.1d, 0.1d, 0d), new(-0.1d, 1.1d, 0d), new(0d, 0d, 1.1d), new(0.25d, -0.3d, 0.15d)).ThrowIfFail();
        return ScalarField.Moved.Of(shell, transform, 0.25d).ThrowIfFail();
    }
}
