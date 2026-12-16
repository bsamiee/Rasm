using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Curves;

[BenchmarkCategory("Curves")]
public class CurvePointsBenchmarks {
    private NurbsCurve? _curve;
    private CurveAddress? _address;
    private Point3d _station;

    [Params(32, 128, 512, 2_048)]
    public int ControlPoints { get; init; }

    [ParamsAllValues]
    public bool PrecomputedParameter { get; init; }

    [GlobalSetup]
    public void Prepare() {
        const double Fraction = 0.635d;
        _curve = DeterministicFixtures.CreateNurbsCurve(ControlPoints);
        DigestValidator.Require(nameof(Fraction), _curve.NormalizedLengthParameter(Fraction, out double parameter));
        _station = _curve.PointAt(parameter);
        _address = PrecomputedParameter
            ? new CurveAddress.Along(CurveMeasure.Parameter, parameter)
            : new CurveAddress.Along(CurveMeasure.NormalizedLength, Fraction);
        Validate();
    }

    [Benchmark]
    public CurvePoint At() => DigestValidator.Required(_curve).At(DigestValidator.Required(_address), order: 3).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
        } finally {
            _curve?.Dispose();
        }
    }

    private void Validate() {
        CurvePoint sample = At();
        DigestValidator.Require(nameof(At), sample.Point.DistanceTo(_station) <= ModelingFixtures.Tolerances.Absolute
            && sample.Derivatives.Count is 3 && sample.Tangent.IsUnitVector);
    }
}
