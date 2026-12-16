using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Meshes;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Meshes;

[BenchmarkCategory("Meshes")]
public class MeshFieldBenchmarks {
    private const double Extent = 512d;
    private const double Slope = 0.25d;
    private Mesh? _site;
    private IO<Seq<(double Level, Seq<Curve> Curves)>>? _contours;
    private Seq<(double Level, Seq<Curve> Curves)> _cuts;

    [Params(128, 256, 512)]
    public int Divisions { get; init; }

    [Params(16, 64, 256)]
    public int Contours { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _site = DeterministicFixtures.CreateGridMesh(Divisions, Divisions, extent: Extent);
        Seq<double> elevations = toSeq(_site.Vertices.Select(static point => point.X + Slope * double.Abs(point.Y - Extent / 2d))).Strict();
        MeshField field = MeshField.Validated(_site, MeshVertexSpace.Vertex, elevations).ThrowIfFail();
        Seq<double> levels = toSeq(Range(0, Contours)).Map(index => Extent * (0.25d + (index + 1d / 3d) / (2 * Contours))).Strict();
        _contours = field.Levels(ModelingFixtures.Tolerances, _site, levels);
    }

    [Benchmark]
    public Seq<(double Level, Seq<Curve> Curves)> Levels() => _cuts = RhinoBenchHost.Run(DigestValidator.Required(_contours));

    [IterationCleanup]
    public void Verify() {
        try {
            double length = double.Hypot(Extent, Extent * Slope);
            DigestValidator.Require(nameof(Levels), _cuts.Count == Contours && _cuts.ForAll(row =>
                row.Curves is [var contour] && double.Abs(contour.GetLength() - length) <= ModelingFixtures.Tolerances.Absolute));
        } finally {
            _cuts.Iter(static row => row.Curves.Iter(static curve => curve.Dispose()));
        }
    }

    [GlobalCleanup]
    public void Release() => _site?.Dispose();
}
