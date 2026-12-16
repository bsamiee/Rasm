using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Booleans;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Booleans;

[BenchmarkCategory("Booleans")]
public class SolidBooleanBenchmarks {
    private Brep? _wall;
    private Seq<Brep> _voids;
    private IO<Shapes<Brep>>? _difference;
    private Shapes<Brep>? _cut;
    private double _volume;

    [Params(4, 12, 36, 108)]
    public int Openings { get; init; }

    [GlobalSetup]
    public void Prepare() {
        const double Bay = 3d;
        const double Thickness = 0.3d;
        const double Height = 3.6d;
        ImmutableArray<double> widths = new DeterministicLcg(311u).Generate(Openings, static (rng, _) => rng.NextRange(0.9d, 2.1d)).Items;
        _wall = Brep.CreateFromBox(new BoundingBox(0d, 0d, 0d, Openings * Bay, Thickness, Height));
        _voids = toSeq(widths).Map(static (width, index) => {
            double center = (index + 0.5d) * Bay;
            return Brep.CreateFromBox(new BoundingBox(center - width / 2d, -Thickness, 0.9d, center + width / 2d, 2d * Thickness, 2.7d));
        }).Strict();
        _volume = (Openings * Bay * Height - widths.Sum() * 1.8d) * Thickness;
        _difference = new SolidBoolean(SetOperation.Difference).Run(ModelingFixtures.Tolerances, new Operands<Brep>([_wall], _voids));
    }

    [Benchmark]
    public Shapes<Brep> Difference() => _cut = RhinoBenchHost.Run(DigestValidator.Required(_difference));

    [IterationCleanup]
    public void Verify() {
        using Shapes<Brep> cut = DigestValidator.Required(_cut);
        DigestValidator.Require(nameof(Difference), cut.Values is [var wall] && wall.IsSolid && cut.Sources is [[0]]
            && double.Abs(wall.GetVolume() - _volume) <= _volume * 1e-6d);
    }

    [GlobalCleanup]
    public void Release() {
        _wall?.Dispose();
        _voids.Iter(static cutter => cutter.Dispose());
    }
}
