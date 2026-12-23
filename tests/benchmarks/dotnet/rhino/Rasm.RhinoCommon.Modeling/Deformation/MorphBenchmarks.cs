using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Deformation;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Deformation")]
public class MorphBenchmarks {
    private const double Length = 100d;

    private RhinoBenchHost.Scope? _scope;
    private IO<Seq<Point3d>>? _flow;
    private IO<Unit>? _verify;

    [Params(64, 256, 1_024, 4_096)]
    public int Points { get; init; }

    [Params(16, 128)]
    public int Stations { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(
            from guide in use(static () => new LineCurve(Point3d.Origin, new Point3d(Length, 0d, 0d)))
            from rail in use(static () => DeterministicFixtures.CreateNurbsCurve(span: Length))
            select (Guide: guide, Rail: rail), (path, cancellation) => {
                Seq<Point3d> points = toSeq(new DeterministicLcg(325u).Generate(Points, (rng, index) => {
                    (Vector3d offset, DeterministicLcg next) = rng.NextTriple(-1d, 1d, static (_, y, z) => new Vector3d(0d, y * 0.5d, z * 0.5d));
                    Point3d center = new(Length * (index + 0.5d) / Points, 0d, 0d);
                    return (index % 16 is 0 ? center : center + offset, next);
                }).Items);
                _flow = new Morph.Along(new Rail(path.Guide), new Rail(path.Rail), new Spacing.Count(Stations)).Points(ModelGrid.Model, points);
                ulong expected = Digest(RhinoBenchHost.Run(_flow, cancellation), path.Rail, points);
                _verify = _flow.Bind(moved => IO.lift(() => DigestValidator.RequireEqual(nameof(Along), expected, Digest(moved, path.Rail, points))));
            }, Cancellation).Scope;

    [Benchmark]
    public Seq<Point3d> Along() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_flow));

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, _verify);

    private static ulong Digest(Seq<Point3d> moved, NurbsCurve rail, Seq<Point3d> points) {
        DigestValidator.Require(nameof(Along), moved.Count == points.Count && moved.Zip(points).ForAll(pair => {
            Point3d target = rail.PointAtNormalizedLength(pair.Second.X / Length);
            double offset = double.Hypot(pair.Second.Y, pair.Second.Z);
            return pair.First.IsValid && double.Abs(pair.First.DistanceTo(target) - offset) <= ModelGrid.Model.Absolute;
        }));
        return DigestValidator.RequireNonZeroDigest(nameof(Along), DigestValidator.HashSpan(moved.AsSpan()));
    }
}
