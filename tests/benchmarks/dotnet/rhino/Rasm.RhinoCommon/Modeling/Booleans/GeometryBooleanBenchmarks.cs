using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Booleans;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Booleans")]
public class GeometryBooleanBenchmarks {
    private RhinoBenchHost.Scope? _scope;
    private Seq<BoundingBox> _voids;
    private IO<BooleanShapes<Brep>>? _difference;
    private BooleanShapes<Brep>? _cut;
    private BoundingBox _wallBounds;
    private double _volume;

    [Params(4, 16, 64)]
    public int Openings { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        const double Bay = 3d;
        const double Thickness = 0.3d;
        const double Height = 3.6d;
        Interval opening = new(0.9d, 2.7d);
        Random random = new(311);
        ImmutableArray<double> widths = [.. Enumerable.Range(0, Openings).Select(_ => double.Lerp(0.9d, 2.1d, random.NextDouble()))];
        _wallBounds = new BoundingBox(0d, 0d, 0d, Openings * Bay, Thickness, Height);
        _voids = toSeq(widths).Map((width, index) => {
            double center = (index + 0.5d) * Bay;
            return new BoundingBox(center - width / 2d, -Thickness, opening.T0, center + width / 2d, 2d * Thickness, opening.T1);
        }).Strict();
        _volume = (Openings * Bay * Height - widths.Sum() * opening.Length) * Thickness;
        (_difference, _scope) = RhinoBenchHost.OpenSession(
            from wall in use(() => Brep.CreateFromBox(_wallBounds))
            from cutters in _voids.MapM(static bounds => use(() => Brep.CreateFromBox(bounds)))
            select new GeometryBoolean(SetOperation.Difference).Run<Brep>(ModelGrid.Model, new Operands([wall], [.. cutters])), cancellationToken: Cancellation);
    }

    [Benchmark]
    public BooleanShapes<Brep> Difference() => _cut = DigestValidator.Required(_scope).Run(DigestValidator.Required(_difference));

    [IterationCleanup]
    public void Verify() {
        using BooleanShapes<Brep> cut = DigestValidator.Required(Interlocked.Exchange(ref _cut, value: null));
        double tolerance = ModelGrid.Model.Absolute;
        DigestValidator.Require(nameof(Difference), cut.Values is [var wall] && wall.IsSolid && cut.Sources is [[0]]
            && double.Abs(wall.GetVolume() - _volume) <= _volume * 1e-6d
            && wall.Faces.Count >= 6 + Openings * 4
            && wall.GetBoundingBox(accurate: true) is var bounds
            && bounds.Min.DistanceTo(_wallBounds.Min) <= tolerance && bounds.Max.DistanceTo(_wallBounds.Max) <= tolerance
            && _voids.ForAll(cutter => !wall.IsPointInside(cutter.Center, tolerance, strictlyIn: true)));
    }

    [GlobalCleanup]
    public void Release() {
        using BooleanShapes<Brep>? remaining = Interlocked.Exchange(ref _cut, value: null);
        RhinoBenchHost.CloseSession(ref _scope);
    }
}
