using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Deformation;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Deformation")]
public class MorphBenchmarks : IDisposable {
    private const double Length = 100d;

    private LineCurve? _guide;
    private NurbsCurve? _rail;
    private IO<Seq<Point3d>>? _flow;
    private Seq<Point3d> _points;
    private ulong _expected;

    [Params(64, 256, 1_024, 4_096)]
    public int Points { get; init; }

    [Params(16, 128)]
    public int Stations { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            _guide = new LineCurve(Point3d.Origin, new Point3d(Length, 0d, 0d));
            _rail = DeterministicFixtures.CreateNurbsCurve(span: Length);
            _points = toSeq(new DeterministicLcg(325u).Generate(Points, (rng, index) => {
                (Vector3d offset, DeterministicLcg next) = rng.NextTriple(-1d, 1d, static (_, y, z) => new Vector3d(0d, y * 0.5d, z * 0.5d));
                Point3d center = new(Length * (index + 0.5d) / Points, 0d, 0d);
                return (index % 16 is 0 ? center : center + offset, next);
            }).Items);
            _flow = new Morph.Along(new Rail(_guide), new Rail(_rail), new Spacing.Count(Stations)).Points(ModelGrid.Model, _points);
            _expected = Digest();
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public Seq<Point3d> Along() => RhinoBenchHost.Run(DigestValidator.Required(_flow), CancellationToken.None);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Along), _expected, Digest());
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using LineCurve? guide = disposing ? Interlocked.Exchange(ref _guide, value: null) : null;
        using NurbsCurve? rail = disposing ? Interlocked.Exchange(ref _rail, value: null) : null;
    }

    private ulong Digest() {
        Seq<Point3d> moved = Along();
        NurbsCurve rail = DigestValidator.Required(_rail);
        DigestValidator.Require(nameof(Along), moved.Count == Points && moved.Zip(_points).ForAll(pair => {
            Point3d target = rail.PointAtNormalizedLength(pair.Second.X / Length);
            double offset = double.Hypot(pair.Second.Y, pair.Second.Z);
            return pair.First.IsValid && double.Abs(pair.First.DistanceTo(target) - offset) <= ModelGrid.Model.Absolute;
        }));
        return DigestValidator.RequireNonZeroDigest(nameof(Along), DigestValidator.HashSpan(moved.AsSpan()));
    }
}
