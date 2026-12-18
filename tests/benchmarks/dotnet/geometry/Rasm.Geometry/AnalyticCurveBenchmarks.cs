using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Geometry.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Curves")]
public class AnalyticCurveBenchmarks {
    private const int Samples = 256;
    private AnalyticCurve.Harmonic? _curve;
    private ImmutableArray<double> _parameters = [];
    private ulong _expected;

    [Params(4, 16, 64)]
    public int Harmonics { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms = toSeq(new DeterministicLcg(53u).Generate(Harmonics, static (rng, index) => {
            int frequency = index + 1;
            (Vector3D<double> cosine, DeterministicLcg next) = rng.NextTriple(-1d, 1d, static (x, y, z) => new Vector3D<double>(x, y, z));
            return ((frequency, cosine / frequency, cosine.Cross(new Vector3D<double>(0d, 0d, 1d)) / frequency), next);
        }).Items);
        AnalyticCurve.Harmonic curve = AnalyticCurve.Harmonic.Validated(terms).ThrowIfFail();
        _curve = curve;
        _parameters = new DeterministicLcg(54u).Generate(Samples, static (rng, index) => {
            (double offset, DeterministicLcg next) = rng.NextRange(0d, 1d);
            return ((index + offset) * double.Tau / Samples, next);
        }).Items;
        toSeq(_parameters.Where(static (_, index) => index % 17 is 0)).Iter(at => {
            Vector3D<double> reference = terms.Fold(default(Vector3D<double>), (sum, term) =>
                sum + term.Cosine * double.Cos(term.Frequency * at) + term.Sine * double.Sin(term.Frequency * at));
            DigestValidator.RequireFiniteInRange(nameof(Evaluate), (curve.At(at) - reference).Length(), 0d, 1e-10d);
        });
        Vector3D<double> total = Evaluate();
        DigestValidator.Require(nameof(Evaluate), double.IsFinite(total.X) && double.IsFinite(total.Y) && double.IsFinite(total.Z));
        _expected = DigestValidator.HashSpan<Vector3D<double>>([total]);
    }

    [Benchmark(OperationsPerInvoke = Samples)]
    public Vector3D<double> Evaluate() => _parameters.Aggregate(default(Vector3D<double>), (total, parameter) => total + DigestValidator.Required(_curve).At(parameter));

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(nameof(Evaluate), _expected, DigestValidator.HashSpan<Vector3D<double>>([Evaluate()]));
}
