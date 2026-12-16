using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Curves;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Curves")]
public class CurveEvaluationBenchmarks {
    private static readonly CurveAddress s_address = new CurveAddress.Along(CurveMeasure.NormalizedLength, 0.635);
    private const int Stations = 1_000;
    private NurbsCurve? _curve;

    [Params(32, 2_048)]
    public int ControlPoints { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _curve = DeterministicFixtures.CreateNurbsCurve(ControlPoints);
        Validate();
    }

    [Benchmark]
    public CurvePoint At() => ProceduralFixtures.Required(_curve).At(s_address, order: 3).ThrowIfFail();

    [Benchmark]
    public double LengthAt() => ProceduralFixtures.Required(_curve).LengthAt(s_address).ThrowIfFail();

    [Benchmark(OperationsPerInvoke = Stations)]
    public double Parameters() {
        ArcLengths lengths = ArcLengths.Of(ProceduralFixtures.Required(_curve)).ThrowIfFail();
        return Enumerable.Range(0, Stations).Sum(station => lengths.Parameter(lengths.Total * station / Stations).ThrowIfFail());
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
        } finally {
            _curve?.Dispose();
        }
    }

    private void Validate() {
        CurvePoint evaluated = At();
        DigestValidator.Require(nameof(At), evaluated.Point.IsValid && evaluated.Derivatives.Count is 3 && evaluated.Tangent.IsUnitVector);
        DigestValidator.Require(nameof(Parameters), double.IsFinite(Parameters()));
        DigestValidator.Require(nameof(LengthAt), Math.Abs(LengthAt() / ProceduralFixtures.Required(_curve).GetLength() - 0.635) < 1e-6);
    }
}
