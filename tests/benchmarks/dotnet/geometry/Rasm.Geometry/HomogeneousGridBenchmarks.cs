using System.Collections.Generic;
using System.Globalization;
using System.Runtime.Intrinsics;
using BenchmarkDotNet.Attributes;
using MathNet.Numerics;
using MathNet.Numerics.LinearAlgebra;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct GridDegree(int U, int V) {
    public override string ToString() => string.Create(CultureInfo.InvariantCulture, $"{U}x{V}");
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Bezier")]
public class HomogeneousGridBenchmarks {
    private static readonly ParameterSpan s_u = ParameterSpan.Validated(0.1d, 0.9d).ThrowIfFail();
    private static readonly ParameterSpan s_v = ParameterSpan.Validated(0.15d, 0.85d).ThrowIfFail();
    private HomogeneousGrid? _grid;
    private ulong _expected;

    [ParamsSource(nameof(Degrees))]
    public GridDegree Degree { get; init; }

    public static IEnumerable<GridDegree> Degrees => [new(3, 3), new(11, 3), new(3, 11), new(11, 11)];

    [GlobalSetup]
    public void Prepare() {
        (int rows, int columns) = (Degree.U + 1, Degree.V + 1);
        int cells = rows * columns;
        ImmutableArray<double> values = new DeterministicLcg(53u).Generate(4 * cells, static (rng, _) => rng.NextRange(-0.08d, 0.08d)).Items;
        Matrix<double>[] power = [.. Enumerable.Range(0, 4).Select(component =>
            Matrix<double>.Build.Dense(rows, columns, (row, column) => (component, row, column) switch {
                (0, 1, 0) => 18d,
                (1, 0, 1) => 9d,
                (2, 1, 1) => 1.5d,
                (3, 0, 0) => 1d,
                _ => values[component * cells + row * columns + column] / (row + column + 1),
            }))];
        _grid = HomogeneousGrid.Validated(power[0], power[1], power[2], power[3]).ThrowIfFail();
        HomogeneousGrid net = Bernstein();
        DigestValidator.Require(nameof(Bernstein), net.Rows == rows && net.Columns == columns);
        Seq((S: 0d, T: 0d), (S: 0.37d, T: 0.61d), (S: 1d, T: 1d)).Iter(sample => {
            double[] uWeights = [
                .. Enumerable.Range(0, rows).Select(index =>
                    SpecialFunctions.Binomial(Degree.U, index) * double.Pow(sample.S, index) * double.Pow(1d - sample.S, Degree.U - index)),
            ];
            double[] vWeights = [
                .. Enumerable.Range(0, columns).Select(index =>
                    SpecialFunctions.Binomial(Degree.V, index) * double.Pow(sample.T, index) * double.Pow(1d - sample.T, Degree.V - index)),
            ];
            Vector256<double> evaluated = Enumerable.Range(0, rows).Aggregate(Vector256<double>.Zero, (sum, row) =>
                Enumerable.Range(0, columns).Aggregate(sum, (acc, column) => acc + net[row, column] * (uWeights[row] * vWeights[column])));
            double uAt = s_u.Start + sample.S * s_u.Length;
            double vAt = s_v.Start + sample.T * s_v.Length;
            toSeq(Enumerable.Range(0, power.Length)).Iter(lane => {
                double reference = Polynomial.Evaluate(uAt, [.. power[lane].EnumerateRows().Select(row => Polynomial.Evaluate(vAt, [.. row]))]);
                DigestValidator.RequireFiniteInRange(nameof(Bernstein), evaluated[lane], reference - 1e-10d, reference + 1e-10d);
            });
        });
        _expected = Digest(net);
    }

    [Benchmark]
    public HomogeneousGrid Bernstein() => DigestValidator.Required(_grid).Bernstein(s_u, s_v);

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Bernstein), _expected, Digest(Bernstein()));

    private static ulong Digest(HomogeneousGrid net)
        => DigestValidator.HashSpan<Vector256<double>>([.. from row in Enumerable.Range(0, net.Rows)
                                                           from column in Enumerable.Range(0, net.Columns)
                                                           select net[row, column]]);
}
