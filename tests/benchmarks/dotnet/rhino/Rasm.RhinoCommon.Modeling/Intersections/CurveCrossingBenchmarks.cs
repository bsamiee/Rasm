using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Intersections;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Intersections;

[BenchmarkCategory("Intersections")]
public class CurveCrossingBenchmarks {
    private NurbsCurve? _rail;
    private IO<CurveEvents>? _crossing;
    private Point3d _station;

    [Params(16, 64, 256, 1_024)]
    public int ControlPoints { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _rail = DeterministicFixtures.CreateNurbsCurve(ControlPoints);
        _station = _rail.PointAt(_rail.Domain.ParameterAt(0.375d));
        _crossing = new CurveCrossing.WithLine(new Line(_station - Vector3d.YAxis, _station + Vector3d.YAxis))
            .Run(ModelingFixtures.Tolerances, _rail);
        Validate();
    }

    [Benchmark]
    public CurveEvents WithLine() => RhinoBenchHost.Run(DigestValidator.Required(_crossing));

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
        } finally {
            _rail?.Dispose();
        }
    }

    private void Validate() => DigestValidator.Require(nameof(WithLine), WithLine().Events is [CurveEvent.Touch touch]
        && touch.OnCurve.DistanceTo(_station) <= ModelingFixtures.Tolerances.Absolute);
}
