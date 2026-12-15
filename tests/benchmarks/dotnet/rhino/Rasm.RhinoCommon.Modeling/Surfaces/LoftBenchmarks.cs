using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Surfaces;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Surfaces;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Modeling")]
public class LoftBenchmarks {
    private Seq<Curve> _floors = [];
    private ulong _expected;

    [Params(4, 32)]
    public int Sections { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _floors = ModelingFixtures.Floors(Sections);
        _expected = DigestValidator.RequireNonZeroDigest(string.Create(CultureInfo.InvariantCulture, $"{Sections} loft sections"), Digest(Run()));
    }

    [Benchmark]
    public Shapes<Brep> Run() => RhinoBenchHost.Run(new Loft.Sections().Run(ModelingFixtures.Tolerances, _floors));

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(string.Create(CultureInfo.InvariantCulture, $"{Sections} loft sections"), _expected, Digest(Run()));
        } finally {
            _floors.Iter(static floor => floor.Dispose());
        }
    }

    private ulong Digest(Shapes<Brep> skins) {
        BoundingBox bounds = skins.Values.Fold(BoundingBox.Empty, static (box, skin) => BoundingBox.Union(box, skin.GetBoundingBox(accurate: true)));
        DigestValidator.Require(nameof(BoundingBox.Max), double.Abs(bounds.Min.Z) <= ModelingFixtures.Tolerances.Absolute
            && double.Abs(bounds.Max.Z - (Sections - 1) * ModelingFixtures.Storey) <= ModelingFixtures.Tolerances.Absolute);
        return DigestValidator.HashSpan([bounds.Min.X, bounds.Min.Y, bounds.Max.X, bounds.Max.Y, ModelingFixtures.Faces(skins.Values)]);
    }
}
