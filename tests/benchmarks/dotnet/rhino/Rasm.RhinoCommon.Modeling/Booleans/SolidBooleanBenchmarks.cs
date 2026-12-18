using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Booleans;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

public enum BooleanPreparation {
    Direct = 0,
    Prepared = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Booleans")]
public class SolidBooleanBenchmarks {
    private Brep? _wall;
    private Seq<Brep> _voids;
    private IO<Shapes<Brep>>? _difference;
    private Shapes<Brep>? _cut;
    private BoundingBox _wallBounds;
    private double _volume;
    private int _expectedFaces;

    [Params(4, 16, 64)]
    public int Openings { get; init; }

    [ParamsAllValues]
    public BooleanPreparation Preparation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        const double Bay = 3d;
        const double Thickness = 0.3d;
        const double Height = 3.6d;
        ImmutableArray<double> widths = new DeterministicLcg(311u).Generate(Openings, static (rng, _) => rng.NextRange(0.9d, 2.1d)).Items;
        _wallBounds = new BoundingBox(0d, 0d, 0d, Openings * Bay, Thickness, Height);
        _wall = Brep.CreateFromBox(_wallBounds);
        _voids = toSeq(widths).Map(static (width, index) => {
            double center = (index + 0.5d) * Bay;
            return Brep.CreateFromBox(new BoundingBox(center - width / 2d, -Thickness, 0.9d, center + width / 2d, 2d * Thickness, 2.7d));
        }).Strict();
        _volume = (Openings * Bay * Height - widths.Sum() * 1.8d) * Thickness;
        _difference = new SolidBoolean(SetOperation.Difference) { Prepare = Preparation is BooleanPreparation.Prepared }
            .Run(ModelingFixtures.Tolerances, new Operands<Brep>([_wall], _voids));
        try {
            using Shapes<Brep> probe = RhinoBenchHost.Run(_difference);
            _expectedFaces = Validate(probe, expectedFaces: None);
        } catch {
            Release();
            throw;
        }
    }

    [Benchmark]
    public Shapes<Brep> Difference() => _cut = RhinoBenchHost.Run(DigestValidator.Required(_difference));

    [IterationCleanup]
    public void Verify() {
        using Shapes<Brep> cut = DigestValidator.Required(_cut);
        _cut = null;
        _ = Validate(cut, Some(_expectedFaces));
    }

    [GlobalCleanup]
    public void Release() {
        using Brep? wall = Interlocked.Exchange(ref _wall, value: null);
        _voids.Iter(static cutter => cutter.Dispose());
        _voids = [];
    }

    private int Validate(Shapes<Brep> cut, Option<int> expectedFaces) {
        DigestValidator.Require(nameof(Difference), cut.Values is [var wall] && wall.IsSolid && cut.Sources is [[0]]
            && double.Abs(wall.GetVolume() - _volume) <= _volume * 1e-6d
            && wall.Faces.Count >= 6 + Openings * 4
            && expectedFaces.ForAll(expected => wall.Faces.Count == expected));
        BoundingBox actual = cut.Values[0].GetBoundingBox(accurate: true);
        DigestValidator.Require(nameof(Difference), actual.Min.DistanceTo(_wallBounds.Min) <= ModelingFixtures.Tolerances.Absolute
            && actual.Max.DistanceTo(_wallBounds.Max) <= ModelingFixtures.Tolerances.Absolute);
        return cut.Values[0].Faces.Count;
    }
}
