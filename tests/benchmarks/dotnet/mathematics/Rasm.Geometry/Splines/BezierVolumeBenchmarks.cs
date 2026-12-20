using Rasm.Geometry.Splines;
using System.Collections.Generic;
using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks.Splines;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct CageDegree(int U, int V, int W) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{U}x{V}x{W}");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Bezier")]
public class BezierVolumeBenchmarks {
    private const int Samples = 1_024;
    private BezierVolume? _volume;
    private ImmutableArray<Vector3D<double>> _parameters = [];
    private readonly Vector3D<double>[] _points = new Vector3D<double>[Samples];

    [ParamsSource(nameof(Cages))]
    public CageDegree Degree { get; init; }

    public static IEnumerable<CageDegree> Cages => [new(3, 3, 3), new(7, 7, 7), new(11, 3, 3), new(3, 3, 11)];

    [GlobalSetup]
    public void Prepare() {
        (int u, int v, int w) = Degree;
        BezierVolume volume = BezierVolume.Validated(u, v, w, toSeq(
            from layer in Enumerable.Range(0, w + 1)
            from row in Enumerable.Range(0, v + 1)
            from column in Enumerable.Range(0, u + 1)
            select Displaced(new(column / (double)u, row / (double)v, layer / (double)w)))).ThrowIfFail();
        _volume = volume;
        _parameters = new DeterministicLcg(31u).Generate(Samples,
            static (rng, _) => rng.NextTriple(0d, 1d, static (x, y, z) => new Vector3D<double>(x, y, z))).Items;
    }

    [Benchmark(OperationsPerInvoke = Samples)]
    public ReadOnlyMemory<Vector3D<double>> Deform() {
        DigestValidator.Required(_volume).AtMany(_parameters.AsSpan(), _points).ThrowIfFail();
        return _points;
    }

    [GlobalCleanup]
    public void CompareDisplacement()
        => DigestValidator.Require(nameof(Deform), _parameters.Zip(_points).All(static pair => (pair.Second - Displaced(pair.First)).Length() <= 1e-9d));

    private static Vector3D<double> Displaced(Vector3D<double> uvw)
        => new(18d * uvw.X + uvw.Y * uvw.Z, 9d * uvw.Y + 1.5d * uvw.X * uvw.Z, 6d * uvw.Z - 0.75d * uvw.X * uvw.Y);
}
