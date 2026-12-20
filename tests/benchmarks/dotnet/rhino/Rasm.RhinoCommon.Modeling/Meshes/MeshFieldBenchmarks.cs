using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Geometry.Fields;
using Rasm.RhinoCommon.Modeling.Meshes;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Meshes;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Meshes")]
public class MeshFieldBenchmarks {
    private const double Extent = 512d;
    private const double Slope = 0.25d;

    private RhinoBenchHost.Scope? _scope;
    private IO<MeshContours>? _contours;
    private Seq<double> _levels;
    private MeshContours? _cuts;

    [Params(128, 256, 512)]
    public int Divisions { get; init; }

    [Params(16, 64, 256)]
    public int Contours { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(use(() => DeterministicFixtures.CreateGridMesh(Divisions, Divisions, extent: Extent)), (site, cancellation) => {
            ScalarField.Measured elevations = new(static point => point.X + Slope * double.Abs(point.Y - Extent / 2d), None);
            MeshField field = RhinoBenchHost.Run(MeshField.Of(site, MeshVertexSpace.Vertex, elevations), cancellation);
            _levels = toSeq(Range(0, Contours)).Map(index => Extent * (0.25d + (index + 1d / 3d) / (2 * Contours))).Strict();
            _contours = field.Levels(ModelGrid.Model, _levels);
            using MeshContours probe = RhinoBenchHost.Run(_contours, cancellation);
            Validate(probe);
        }, Cancellation).Scope;

    [Benchmark]
    public MeshContours Levels() => _cuts = DigestValidator.Required(_scope).Run(DigestValidator.Required(_contours));

    [IterationCleanup]
    public void Verify() {
        using MeshContours cuts = DigestValidator.Required(Interlocked.Exchange(ref _cuts, value: null));
        Validate(cuts);
    }

    [GlobalCleanup]
    public void Release() {
        using MeshContours? remaining = Interlocked.Exchange(ref _cuts, value: null);
        RhinoBenchHost.CloseSession(ref _scope);
    }

    private void Validate(MeshContours contours) {
        double length = double.Hypot(Extent, Extent * Slope);
        double tolerance = ModelGrid.Model.Absolute;
        DigestValidator.Require(nameof(Levels), contours.Cuts.Map(static row => row.Level).SequenceEqual(_levels) && contours.Cuts.ForAll(row =>
            row.Curves is [var contour]
            && double.Abs(contour.GetLength() - length) <= tolerance
            && contour.TryGetPolyline(out Polyline points) && points.All(point => double.Abs(point.X + Slope * double.Abs(point.Y - Extent / 2d) - row.Level) <= tolerance)
            && double.Abs(double.Min(contour.PointAtStart.Y, contour.PointAtEnd.Y)) <= tolerance
            && double.Abs(double.Max(contour.PointAtStart.Y, contour.PointAtEnd.Y) - Extent) <= tolerance));
    }
}
