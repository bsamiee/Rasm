using System.Globalization;
using BenchmarkDotNet.Attributes;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Bezier")]
public class PolynomialPatchBenchmarks {
    private PolynomialPatch? _patch;
    private ulong _expected;

    [Params(3, 11)]
    public int Degree { get; init; }

    [GlobalSetup]
    public void Prepare() {
        (int side, int cells) = (Degree + 1, (Degree + 1) * (Degree + 1));
        ImmutableArray<double> values = new DeterministicLcg(53u).Generate(4 * cells, (rng, index) => {
            (double delta, DeterministicLcg next) = rng.NextRange(-0.2d, 0.2d);
            double bias = (index / cells) switch { 0 => 0d, 1 => 0.5d, 2 => -0.25d, _ => 1.5d };
            return (bias + (index % cells / side * 0.1d) + (index % side * 0.15d) + delta, next);
        }).Items;
        Seq<Matrix<double>> components = toSeq(Range(0, 4)).Map(component => Matrix<double>.Build.DenseOfRowMajor(side, side, values.Skip(component * cells).Take(cells))).Strict();
        PolynomialPatch patch = new(HomogeneousGrid.Validated(components[0], components[1], components[2], components[3]).ThrowIfFail(),
            ParameterSpan.Validated(0.1d, 0.9d).ThrowIfFail(), ParameterSpan.Validated(0.15d, 0.85d).ThrowIfFail());
        _patch = patch;
        HomogeneousGrid net = Net();
        double corner = Polynomial.Evaluate(patch.U.Start, [.. components[0].EnumerateRows().Select(row => Polynomial.Evaluate(patch.V.Start, [.. row]))]);
        DigestValidator.RequireFiniteInRange(Label, net.X[0, 0], corner - 1e-12d, corner + 1e-12d);
        _expected = Digest(net);
    }

    [Benchmark]
    public HomogeneousGrid Net() => ProceduralFixtures.Required(_patch).Net;

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Label, _expected, Digest(Net()));

    private string Label => string.Create(CultureInfo.InvariantCulture, $"PolynomialPatch.Net degree {Degree}");

    private ulong Digest(HomogeneousGrid net)
        => DigestValidator.RequireNonZeroDigest(Label, DigestValidator.HashSpan([.. net.X.ToColumnMajorArray(), .. net.Y.ToColumnMajorArray(), .. net.Z.ToColumnMajorArray(), .. net.W.ToColumnMajorArray()]));
}
