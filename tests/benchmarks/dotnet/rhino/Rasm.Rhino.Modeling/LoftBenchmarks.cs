using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Rhino.Modeling.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class LoftBenchmarks {
    private Seq<Curve> _floors = [];
    private Loft? _loft;
    private ulong _expected;

    [Params(4, 32)]
    public int Sections { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _floors = ModelingFixtures.Floors(Sections);
        _loft = new Loft(_floors);
        _expected = DigestValidator.RequireNonZeroDigest($"floors-{Sections}", Digest(ToBreps()));
    }

    [Benchmark]
    public Seq<Brep> ToBreps() => RhinoBenchHost.Run(ProceduralFixtures.Required(_loft).ToBreps(ModelingFixtures.Tolerances));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual($"floors-{Sections}", _expected, Digest(ToBreps()));
        } finally {
            _floors.Iter(static floor => floor.Dispose());
        }
    }

    private ulong Digest(Seq<Brep> skins) {
        BoundingBox bounds = skins.Fold(BoundingBox.Empty, static (box, skin) => BoundingBox.Union(box, skin.GetBoundingBox(accurate: true)));
        DigestValidator.Require($"floors-{Sections}-height", double.Abs(bounds.Min.Z) <= ModelingFixtures.Tolerances.Absolute
            && double.Abs(bounds.Max.Z - ((Sections - 1) * ModelingFixtures.Storey)) <= ModelingFixtures.Tolerances.Absolute);
        return DigestValidator.HashSpan<double>([bounds.Min.X, bounds.Min.Y, bounds.Max.X, bounds.Max.Y, ModelingFixtures.Faces(skins)]);
    }
}
