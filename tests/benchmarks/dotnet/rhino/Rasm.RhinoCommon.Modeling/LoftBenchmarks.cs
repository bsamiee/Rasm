using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.RhinoCommon.Modeling.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class LoftBenchmarks {
    private Loft? _loft;
    private ulong _expected;

    [Params(4, 32)]
    public int Sections { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _loft = new Loft(ModelingFixtures.Floors(Sections));
        _expected = DigestValidator.RequireNonZeroDigest(string.Create(CultureInfo.InvariantCulture, $"{Sections} loft sections"), Digest(ToBreps()));
    }

    [Benchmark]
    public Seq<Brep> ToBreps() => RhinoBenchHost.Run(ProceduralFixtures.Required(_loft).ToBreps(ModelingFixtures.Tolerances));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(string.Create(CultureInfo.InvariantCulture, $"{Sections} loft sections"), _expected, Digest(ToBreps()));
        } finally {
            _loft?.Sections.Iter(static floor => floor.Dispose());
        }
    }

    private ulong Digest(Seq<Brep> skins) {
        BoundingBox bounds = skins.Fold(BoundingBox.Empty, static (box, skin) => BoundingBox.Union(box, skin.GetBoundingBox(accurate: true)));
        DigestValidator.Require(nameof(BoundingBox.Max), double.Abs(bounds.Min.Z) <= ModelingFixtures.Tolerances.Absolute
            && double.Abs(bounds.Max.Z - ((Sections - 1) * ModelingFixtures.Storey)) <= ModelingFixtures.Tolerances.Absolute);
        return DigestValidator.HashSpan([bounds.Min.X, bounds.Min.Y, bounds.Max.X, bounds.Max.Y, ModelingFixtures.Faces(skins)]);
    }
}
