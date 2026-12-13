using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Geometry;

namespace Rasm.RhinoCommon.Modeling.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ScalarFieldsCase(string Name, int Resolution, ScalarField Field) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class ScalarFieldsBenchmarks {
    private static readonly BoundingBox s_domain = new(new Point3d(-4d, -4d, -4d), new Point3d(4d, 4d, 4d));
    private (int Vertices, int Faces) _expected;

    [ParamsSource(nameof(Cases))]
    public ScalarFieldsCase Case { get; init; } = Cases().First();

    public static IEnumerable<ScalarFieldsCase> Cases()
        => from field in Seq<(string Label, ScalarField Value)>(("gyroid", new ScalarField.Level(static p =>
                   (DScalar3<double>.Sin(p.X) * DScalar3<double>.Cos(p.Y))
                   + (DScalar3<double>.Sin(p.Y) * DScalar3<double>.Cos(p.Z))
                   + (DScalar3<double>.Sin(p.Z) * DScalar3<double>.Cos(p.X)))), ("csg", Composite()))
           from resolution in Seq(32, 128)
           select new ScalarFieldsCase(string.Create(CultureInfo.InvariantCulture, $"{field.Label}-{resolution}"), resolution, field.Value);

    [GlobalSetup]
    public void Prepare() {
        _expected = Isosurface();
        DigestValidator.Require(Case.Name, _expected is { Vertices: > 0, Faces: > 0 });
    }

    [Benchmark]
    public (int Vertices, int Faces) Isosurface() {
        using Mesh mesh = RhinoBenchHost.Run(ScalarFields.Isosurface(Case.Field, Case.Resolution, rootFindingSteps: 4, Some(s_domain)));
        return (mesh.Vertices.Count, mesh.Faces.Count);
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Case.Name, _expected, Isosurface());

    private static ScalarField.Moved Composite() {
        ScalarField.Ball core = ScalarField.Ball.Validated(new(0d, 0d, 0d), 2.5d).ThrowIfFail();
        ScalarField.Box frame = new(Bounds.Validated(new(-2d, -2d, -2d), new(2d, 2d, 2d)).ThrowIfFail());
        ScalarField.Blend blended = ScalarField.Blend.Validated(core, frame, 0.35d).ThrowIfFail();
        ScalarField.HalfSpace cut = ScalarField.HalfSpace.Validated(new(0d, 0d, 1.2d), new(0.2d, 0.1d, 1d)).ThrowIfFail();
        ScalarField.Shell shell = new(new ScalarField.Difference(blended, cut), ScalarField.Uniform.Validated(0.25d).ThrowIfFail());
        AffineMap transform = AffineMap.Validated(new(1.1d, 0.1d, 0d), new(-0.1d, 1.1d, 0d), new(0d, 0d, 1.1d), new(0.25d, -0.3d, 0.15d)).ThrowIfFail();
        return ScalarField.Moved.Of(shell, transform, 0.25d).ThrowIfFail();
    }
}
