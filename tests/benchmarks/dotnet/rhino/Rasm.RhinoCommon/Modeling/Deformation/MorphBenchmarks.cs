using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Deformation;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Deformation")]
public class MorphBenchmarks : OperationBenchmark<Seq<Point3d>> {
    private const double Length = 100d;

    [Params(64, 256, 1_024, 4_096)]
    public int Points { get; init; }

    [Params(16, 128)]
    public int Stations { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _ = Open(
            from guide in use(static () => new LineCurve(Point3d.Origin, new Point3d(Length, 0d, 0d)))
            from rail in use(static () => SceneSpec.CreateNurbsCurve(span: Length))
            select (Guide: guide, Rail: rail), (path, cancellation) => {
                Random random = new(325);
                Seq<Point3d> points = toSeq(Enumerable.Range(0, Points)).Map(index => new Point3d(Length * (index + 0.5d) / Points, Offset(index), Offset(index))).Strict();
                PrepareWork(new Morph.Along(path.Guide, path.Rail, new Spacing.Count(Stations)).With(ModelGrid.Model, prepared => prepared.Points(points)), nameof(Along), moved => Digest(moved, path.Rail, points), cancellation);

                double Offset(int index) => index % 16 is 0 ? 0d : double.Lerp(-0.5d, 0.5d, random.NextDouble());
            });

    [Benchmark]
    public Seq<Point3d> Along() => Measure();

    private static ulong Digest(Seq<Point3d> moved, NurbsCurve rail, Seq<Point3d> points) {
        DigestValidator.Require(nameof(Along), moved.Count == points.Count && moved.Zip(points).ForAll(pair => {
            Point3d target = rail.PointAtNormalizedLength(pair.Second.X / Length);
            double offset = double.Hypot(pair.Second.Y, pair.Second.Z);
            return pair.First.IsValid && double.Abs(pair.First.DistanceTo(target) - offset) <= ModelGrid.Model.Absolute;
        }));
        return DigestValidator.HashSpan(moved.AsSpan());
    }
}
