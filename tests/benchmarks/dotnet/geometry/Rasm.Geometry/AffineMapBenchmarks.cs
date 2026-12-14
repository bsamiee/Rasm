using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Transforms")]
public class AffineMapBenchmarks {
    private static readonly AffineMap s_placement = AffineMap.Validated(new(0d, 1d, 0d), new(-1d, 0d, 0d), new(0d, 0d, 1d), new(18d, 36d, 3.6d)).ThrowIfFail();
    private ImmutableArray<Vector3D<double>> _points = [];
    private ulong _expected;

    [Params(256, 262_144)]
    public int Vertices { get; init; }

    [GlobalSetup(Target = nameof(Apply))]
    public void PrepareApply() {
        _points = GeometryFixtures.Points(Vertices, -120d, 120d, 91u);
        _expected = Digest();
    }

    [GlobalSetup(Target = nameof(Validated))]
    public void PrepareValidated() {
        _points = GeometryFixtures.Points(Vertices, 0.5d, 2d, 92u);
        DigestValidator.Require(nameof(Validated), Validated() > 0);
    }

    [Benchmark]
    public int Validated()
        => _points.Count(static scale => AffineMap.Validated(new(0d, scale.X, 0d), new(-scale.Y, 0d, 0d), new(0d, 0d, scale.Z), scale).ThrowIfFail().UniformScale(0.5d).IsSome);

    [Benchmark]
    public ImmutableArray<Vector3D<double>> Apply() => [.. _points.Select(s_placement.Apply)];

    [GlobalCleanup(Target = nameof(Apply))]
    public void VerifyApply() => DigestValidator.RequireEqual(nameof(Apply), _expected, Digest());

    private ulong Digest() {
        ImmutableArray<Vector3D<double>> placed = Apply();
        DigestValidator.Require(nameof(Apply), placed.Length == Vertices && placed[0].X == 18d - _points[0].Y && placed[0].Y == 36d + _points[0].X);
        return DigestValidator.HashSpan(placed.AsSpan());
    }
}
