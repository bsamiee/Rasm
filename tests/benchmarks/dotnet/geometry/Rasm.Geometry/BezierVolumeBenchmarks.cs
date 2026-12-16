using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct CageDegree(int U, int V, int W) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{U}x{V}x{W}");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Bezier")]
public class BezierVolumeBenchmarks {
    private const int Samples = 1_024;
    private BezierVolume _volume = BezierVolume.Validated(1, 1, 1, toSeq(Enumerable.Repeat(default(Vector3D<double>), 8))).ThrowIfFail();
    private ImmutableArray<Vector3D<double>> _parameters = [];
    private ulong _expected;

    [ParamsSource(nameof(Cages))]
    public CageDegree Degree { get; init; }

    public static IEnumerable<CageDegree> Cages => [new(3, 3, 3), new(7, 7, 7), new(11, 3, 3), new(3, 3, 11)];

    [GlobalSetup]
    public void Prepare() {
        static Vector3D<double> Displaced(Vector3D<double> uvw) => new(18d * uvw.X + uvw.Y * uvw.Z, 9d * uvw.Y + 1.5d * uvw.X * uvw.Z, 6d * uvw.Z - 0.75d * uvw.X * uvw.Y);

        (int u, int v, int w) = Degree;
        _volume = BezierVolume.Validated(u, v, w, toSeq(
            from layer in Enumerable.Range(0, w + 1)
            from row in Enumerable.Range(0, v + 1)
            from column in Enumerable.Range(0, u + 1)
            select Displaced(new(column / (double)u, row / (double)v, layer / (double)w)))).ThrowIfFail();
        _parameters = new DeterministicLcg(31u).Generate(Samples,
            static (rng, _) => rng.NextTriple(0d, 1d, static (x, y, z) => new Vector3D<double>(x, y, z))).Items;
        DigestValidator.Require(nameof(DeformPoints), _parameters.All(at => (_volume.At(at) - Displaced(at)).Length() <= 1e-9d));
        _expected = DigestValidator.HashSpan<Vector3D<double>>([DeformPoints()]);
    }

    [Benchmark(OperationsPerInvoke = Samples)]
    public Vector3D<double> DeformPoints() {
        Vector3D<double> total = default;
        foreach (Vector3D<double> parameter in _parameters.AsSpan())
            total += _volume.At(parameter);

        return total;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(DeformPoints), _expected, DigestValidator.HashSpan<Vector3D<double>>([DeformPoints()]));
}
