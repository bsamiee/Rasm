using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Rhino.Modeling.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class FlatteningBenchmarks {
    private const double Panel = 1.5d;
    private const int Storeys = 4;
    private Brep? _facade;
    private Seq<Curve> _floors = [];
    private Seq<Point3d> _anchors = [];
    private ulong _expected;

    [Params(8, 64)]
    public int Folds { get; init; }

    [GlobalSetup]
    public void Prepare() {
        using PolylineCurve profile = new(toSeq(Range(0, Folds + 1)).Map(static index => new Point3d(index * Panel, index % 2 * Panel * 0.4d, 0d)));
        using Extrusion extrusion = ProceduralFixtures.Required(Extrusion.Create(profile, Storeys * ModelingFixtures.Storey, cap: false));
        _facade = ProceduralFixtures.Required(extrusion.ToBrep(splitKinkyFaces: true));
        _floors = toSeq(Range(1, Storeys - 1)).Map(level => (Curve)new PolylineCurve(toSeq(Range(0, Folds + 1)).Map(index => new Point3d(index * Panel, index % 2 * Panel * 0.4d, level * ModelingFixtures.Storey)))).Strict();
        _anchors = toSeq(Range(0, Folds)).Map(static index => new Point3d((index + 0.5d) * Panel, (index % 2 + 0.5d) * Panel * 0.4d, Storeys * ModelingFixtures.Storey * 0.5d)).Strict();
        _expected = DigestValidator.RequireNonZeroDigest($"folds-{Folds}", Digest(Unroll()));
    }

    [Benchmark]
    public UnrollResult Unroll() =>
        RhinoBenchHost.Run(Flattening.Unroll(ModelingFixtures.Tolerances, ProceduralFixtures.Required(_facade), None, _floors, _anchors, []));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual($"folds-{Folds}", _expected, Digest(Unroll()));
        } finally {
            _facade?.Dispose();
            _floors.Iter(static floor => floor.Dispose());
        }
    }

    private ulong Digest(UnrollResult unrolled) {
        double area = unrolled.Flat.Fold(0d, static (sum, brep) => {
            using (brep)
                return sum + brep.GetArea();
        });
        double length = unrolled.Curves.Fold(0d, static (sum, carried) => {
            using (carried.Curve)
                return sum + carried.Curve.GetLength();
        });
        double run = Folds * double.Hypot(Panel, Panel * 0.4d);
        DigestValidator.Require($"folds-{Folds}-isometric", double.Abs(area - (run * Storeys * ModelingFixtures.Storey)) <= area * 1e-6d && double.Abs(length - (run * (Storeys - 1))) <= length * 1e-6d);
        DigestValidator.Require($"folds-{Folds}-carried", unrolled.Points.Count == Folds && unrolled.Curves.ForAll(static carried => carried.Source.IsSome));
        return DigestValidator.HashSpan<double>([area, length, unrolled.Flat.Count]);
    }
}
