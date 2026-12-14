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

    [GlobalSetup]
    public void Prepare() {
        _points = GeometryFixtures.Points(Vertices, -120d, 120d, 91u);
        _expected = Digest();
    }

    [Benchmark]
    public ImmutableArray<Vector3D<double>> Apply() => [.. _points.Select(s_placement.Apply)];

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Apply), _expected, Digest());

    private ulong Digest() {
        ImmutableArray<Vector3D<double>> placed = Apply();
        DigestValidator.Require(nameof(Apply), placed.Length == Vertices && placed[0].X == 18d - _points[0].Y && placed[0].Y == 36d + _points[0].X);
        return DigestValidator.HashSpan(placed.AsSpan());
    }
}
