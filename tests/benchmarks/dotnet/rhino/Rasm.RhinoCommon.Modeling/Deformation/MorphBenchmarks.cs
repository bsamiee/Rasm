using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Deformation;

[BenchmarkCategory("Deformation")]
public class MorphBenchmarks {
    private const double Length = 100d;
    private LineCurve? _guide;
    private NurbsCurve? _rail;
    private IO<Seq<Point3d>>? _flow;
    private Seq<Point3d> _points;

    [Params(64, 256, 1_024, 4_096)]
    public int Points { get; init; }

    [Params(16, 128)]
    public int Stations { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _guide = new LineCurve(Point3d.Origin, new Point3d(Length, 0d, 0d));
        _rail = DeterministicFixtures.CreateNurbsCurve(span: Length);
        _points = toSeq(new DeterministicLcg(325u).Generate(Points, (rng, index) => {
            (Vector3d offset, DeterministicLcg next) = rng.NextVector(0.5d);
            Point3d center = new(Length * (index + 0.5d) / Points, 0d, 0d);
            return (index % 16 is 0 ? center : center + new Vector3d(0d, offset.Y, offset.Z), next);
        }).Items);
        _flow = new Morph.Along(new Rail(_guide), new Rail(_rail), new Spacing.Count(Stations)).Points(ModelingFixtures.Tolerances, _points);
        Validate();
    }

    [Benchmark]
    public Seq<Point3d> FlowAlongRail() => RhinoBenchHost.Run(DigestValidator.Required(_flow));

    [GlobalCleanup]
    public void Verify() {
        try {
            Validate();
        } finally {
            _guide?.Dispose();
            _rail?.Dispose();
        }
    }

    private void Validate() {
        Seq<Point3d> moved = FlowAlongRail();
        NurbsCurve rail = DigestValidator.Required(_rail);
        DigestValidator.Require(nameof(FlowAlongRail), moved.Count == Points && moved.ForAll(static point => point.IsValid)
            && Enumerable.Range(0, Points / 16).All(sample =>
                moved[sample * 16].DistanceTo(rail.PointAtNormalizedLength(_points[sample * 16].X / Length)) <= ModelingFixtures.Tolerances.Absolute));
    }
}
