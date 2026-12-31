using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Deformation;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Deformation")]
public class CageLatticeBenchmarks {
    private static readonly Transform s_lean = new(1d) { M02 = 0.5 };
    private static readonly Vector3d s_pull = new(3d, -2d, 5d);

    private RhinoBenchHost.Scope? _scope;
    private IO<Seq<Point3d>>? _drag;
    private IO<Unit>? _verify;

    [Params(4, 16)]
    public int PointsPerAxis { get; init; }

    [Params(1_024, 65_536)]
    public int Points { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(
            IO.lift(() =>
                from rest in CageLattice.Around(new Box(Plane.WorldXY, new BoundingBox(-1d, -1d, -1d, 1d, 1d, 1d)), (3, PointsPerAxis), (3, PointsPerAxis), (3, PointsPerAxis))
                from lean in s_lean.ToAffine()
                from leaning in CageLattice.Validated(rest.ToParameters, rest.Net.Transformed(lean))
                select leaning),
            (lattice, cancellation) => {
                Random random = new(325);
                Seq<Point3d> points = toSeq(Enumerable.Range(0, Points)).Map(_ => new Point3d(Drawn(), Drawn(), Drawn())).Strict();
                _drag = IO.lift(() => lattice.Edited(((1, 1, 1), s_pull)).Bind(dragged => dragged.At(points)));
                ulong expected = Digest(RhinoBenchHost.Run(_drag, cancellation), points);
                _verify = _drag.Bind(moved => IO.lift(() => DigestValidator.RequireEqual(nameof(Drag), expected, Digest(moved, points))));

                double Drawn() => double.Lerp(-1d, 1d, random.NextDouble());
            }, Cancellation).Scope;

    [Benchmark]
    public Seq<Point3d> Drag() => DigestValidator.Required(_scope).Run(DigestValidator.Required(_drag));

    private static ulong Digest(Seq<Point3d> moved, Seq<Point3d> points) {
        DigestValidator.Require(nameof(Drag), moved.Count == points.Count && moved.Zip(points).ForAll(static pair => {
            Vector3d by = pair.First - s_lean * pair.Second;
            double share = by * s_pull / s_pull.SquareLength;
            return share is >= -1e-9 and <= 1d && (by - share * s_pull).Length <= ModelGrid.Model.Absolute;
        }) && moved.Zip(points).Exists(static pair => pair.First.DistanceTo(s_lean * pair.Second) > ModelGrid.Model.Absolute));
        return DigestValidator.HashSpan(moved.AsSpan());
    }

    [GlobalCleanup]
    public void Verify() => RhinoBenchHost.CloseSession(ref _scope, _verify);
}
