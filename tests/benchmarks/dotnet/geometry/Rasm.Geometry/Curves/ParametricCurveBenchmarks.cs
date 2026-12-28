using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Benchmarks.Curves;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Curves")]
public class ParametricCurveBenchmarks {
    private const int Samples = 256;
    private ParametricCurve? _curve;
    private ImmutableArray<double> _parameters = [];

    [Params(4, 16, 64)]
    public int Harmonics { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Seq<(int Frequency, Vector3D<double> Cosine, Vector3D<double> Sine)> terms = toSeq(new DeterministicLcg(53u).Generate(Harmonics, static (rng, index) => {
            int frequency = index + 1;
            (Vector3D<double> cosine, DeterministicLcg next) = rng.NextTriple(-1d, 1d, static (x, y, z) => new Vector3D<double>(x, y, z));
            return ((frequency, cosine / frequency, cosine.Cross(new Vector3D<double>(0d, 0d, 1d)) / frequency), next);
        }).Items);
        ParametricCurve curve = ParametricCurve.Harmonic.Validated(terms).ThrowIfFail();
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
    }

    [Benchmark(OperationsPerInvoke = Samples)]
    public Vector3D<double> Evaluate() => _parameters.Aggregate(default(Vector3D<double>), (total, parameter) => total + DigestValidator.Required(_curve).At(parameter));
}

[BenchmarkCategory("Curves")]
public class CurveCrossingBenchmarks {
    private const double Tolerance = 1e-4d;
    private ParametricCurve? _sine;
    private ParametricCurve? _cosine;

    [Params(4, 16, 64)]
    public int Waves { get; init; }

    [GlobalSetup]
    public void Prepare() {
        ParameterSpan domain = ParameterSpan.Validated(0d, double.Tau * Waves).ThrowIfFail();
        Seq<double> breaks = toSeq(Enumerable.Range(1, Waves - 1)).Map(static wave => double.Tau * wave).Strict();
        _sine = new ParametricCurve.Function(static at => new(at, DDScalar1<double>.Sin(at), DDScalar1<double>.Zero), domain, breaks);
        _cosine = new ParametricCurve.Function(static at => new(at, DDScalar1<double>.Cos(at), DDScalar1<double>.Zero), domain, breaks);
        Seq<(CurvePoint First, CurvePoint Second)> crossings = Cross();
        DigestValidator.RequireEqual(nameof(Cross), 2 * Waves, crossings.Count);
        crossings.Map(static (crossing, index) => double.Abs(crossing.First.Parameter - double.Pi * (index + 0.25d)))
            .Iter(static error => DigestValidator.RequireFiniteInRange(nameof(Cross), error, 0d, 1e-9d));
    }

    [Benchmark]
    public Seq<(CurvePoint First, CurvePoint Second)> Cross()
        => DigestValidator.Required(_sine).Crossings(DigestValidator.Required(_cosine), Tolerance).ThrowIfFail();
}
