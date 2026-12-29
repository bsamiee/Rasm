using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Deformation;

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
                Random random = new(325);
                Seq<Point3d> points = toSeq(Enumerable.Range(0, Points)).Map(index => new Point3d(Length * (index + 0.5d) / Points, Offset(index), Offset(index))).Strict();
                _flow = new Morph.Along(path.Guide, path.Rail, new Spacing.Count(Stations)).With(ModelGrid.Model, prepared => prepared.Points(points));
                ulong expected = Digest(RhinoBenchHost.Run(_flow, cancellation), path.Rail, points);
                _verify = _flow.Bind(moved => IO.lift(() => DigestValidator.RequireEqual(nameof(Along), expected, Digest(moved, path.Rail, points))));

                double Offset(int index) => index % 16 is 0 ? 0d : double.Lerp(-0.5d, 0.5d, random.NextDouble());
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
        return DigestValidator.HashSpan(moved.AsSpan());
    }
}
