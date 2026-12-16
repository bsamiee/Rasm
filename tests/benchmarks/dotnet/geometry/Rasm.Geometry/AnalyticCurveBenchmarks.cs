using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Curves")]
public class AnalyticCurveBenchmarks {
    private const int Samples = 256;
    private AnalyticCurve.Harmonic _curve = AnalyticCurve.Harmonic.Validated(Seq(new HarmonicTerm(1, new(1d, 0d, 0d), default))).ThrowIfFail();
    private ImmutableArray<double> _parameters = [];
    private ulong _expected;

    [Params(4, 16, 64)]
    public int Harmonics { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Seq<HarmonicTerm> terms = toSeq(new DeterministicLcg(53u).Generate(Harmonics, static (rng, index) => {
            int frequency = index + 1;
            (Vector3D<double> cosine, DeterministicLcg next) = rng.NextTriple(-1d, 1d, static (x, y, z) => new Vector3D<double>(x, y, z));
            return (new HarmonicTerm(frequency, cosine / frequency, cosine.Cross(new Vector3D<double>(0d, 0d, 1d)) / frequency), next);
        }).Items);
        _curve = AnalyticCurve.Harmonic.Validated(terms).ThrowIfFail();
        _parameters = new DeterministicLcg(54u).Generate(Samples, static (rng, index) => {
            (double offset, DeterministicLcg next) = rng.NextRange(0d, 1d);
            return ((index + offset) * double.Tau / Samples, next);
        }).Items;
        toSeq(_parameters.Where(static (_, index) => index % 17 is 0)).Iter(at => {
            Vector3D<double> reference = terms.Fold(default(Vector3D<double>), (sum, term) =>
                sum + term.Cosine * double.Cos(term.Frequency * at) + term.Sine * double.Sin(term.Frequency * at));
            DigestValidator.RequireFiniteInRange(nameof(SampleHarmonic), (_curve.At(at) - reference).Length(), 0d, 1e-10d);
        });
        Vector3D<double> total = SampleHarmonic();
        DigestValidator.Require(nameof(SampleHarmonic), double.IsFinite(total.X) && double.IsFinite(total.Y) && double.IsFinite(total.Z));
        _expected = DigestValidator.HashSpan<Vector3D<double>>([total]);
    }

    [Benchmark(OperationsPerInvoke = Samples)]
    public Vector3D<double> SampleHarmonic() {
        Vector3D<double> total = default;
        foreach (double parameter in _parameters.AsSpan())
            total += _curve.At(parameter);

        return total;
    }

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(SampleHarmonic), _expected, DigestValidator.HashSpan<Vector3D<double>>([SampleHarmonic()]));
}
