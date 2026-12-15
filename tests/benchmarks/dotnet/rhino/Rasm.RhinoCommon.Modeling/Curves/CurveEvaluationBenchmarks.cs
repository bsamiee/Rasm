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
    public CurveJet Jet() => CurveEvaluation.Jet(ProceduralFixtures.Required(_curve), s_address, 3, CurveEvaluationSide.Default).ThrowIfFail();

    [Benchmark]
    public double LengthAt() => CurveEvaluation.LengthAt(ProceduralFixtures.Required(_curve), s_address).ThrowIfFail();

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
        CurveJet evaluated = Jet();
        DigestValidator.Require(nameof(Jet), evaluated.At.Point.IsValid && evaluated.Derivatives.Count is 3 && evaluated.Tangent.IsUnitVector);
        DigestValidator.Require(nameof(Parameters), double.IsFinite(Parameters()));
        DigestValidator.Require(nameof(LengthAt), Math.Abs(LengthAt() / ProceduralFixtures.Required(_curve).GetLength() - 0.635) < 1e-6);
    }
}
