using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Meshes;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Meshes;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Meshes")]
public class MeshFieldBenchmarks {
    private const double Extent = 512d;
    private const double Slope = 0.25d;

    private Mesh? _site;
    private IO<Seq<(double Level, Seq<Curve> Curves)>>? _contours;
    private Seq<double> _levels;
    private Seq<(double Level, Seq<Curve> Curves)> _cuts;

    [Params(128, 256, 512)]
    public int Divisions { get; init; }

    [Params(16, 64, 256)]
    public int Contours { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Mesh site = DeterministicFixtures.CreateGridMesh(Divisions, Divisions, extent: Extent);
        _site = site;
        try {
            Seq<double> elevations = toSeq(site.Vertices.Select(static point => point.X + Slope * double.Abs(point.Y - Extent / 2d))).Strict();
            MeshField field = MeshField.Validated(site, MeshVertexSpace.Vertex, elevations).ThrowIfFail();
            _levels = toSeq(Range(0, Contours)).Map(index => Extent * (0.25d + (index + 1d / 3d) / (2 * Contours))).Strict();
            _contours = field.Levels(ModelGrid.Model, site, _levels);
            Seq<(double Level, Seq<Curve> Curves)> probe = RhinoBenchHost.Run(_contours, CancellationToken.None);
            ValidateAndDispose(probe);
        } catch {
            Release();
            throw;
        }
    }

    [Benchmark]
    public Seq<(double Level, Seq<Curve> Curves)> Levels() => _cuts = RhinoBenchHost.Run(DigestValidator.Required(_contours), CancellationToken.None);

    [IterationCleanup]
    public void Verify() {
        Seq<(double Level, Seq<Curve> Curves)> cuts = _cuts;
        _cuts = [];
        ValidateAndDispose(cuts);
    }

    [GlobalCleanup]
    public void Release() {
        using Mesh? site = Interlocked.Exchange(ref _site, value: null);
    }

    private void ValidateAndDispose(Seq<(double Level, Seq<Curve> Curves)> cuts) {
        try {
            double length = double.Hypot(Extent, Extent * Slope);
            double tolerance = ModelGrid.Model.Absolute;
            DigestValidator.Require(nameof(Levels), cuts.Map(static row => row.Level).SequenceEqual(_levels) && cuts.ForAll(row =>
                row.Curves is [var contour]
                && double.Abs(contour.GetLength() - length) <= tolerance
                && contour.TryGetPolyline(out Polyline points) && points.All(point => double.Abs(point.X + Slope * double.Abs(point.Y - Extent / 2d) - row.Level) <= tolerance)
                && double.Abs(double.Min(contour.PointAtStart.Y, contour.PointAtEnd.Y)) <= tolerance
                && double.Abs(double.Max(contour.PointAtStart.Y, contour.PointAtEnd.Y) - Extent) <= tolerance));
        } finally {
            cuts.Iter(static row => row.Curves.Iter(static curve => curve.Dispose()));
        }
    }
}
