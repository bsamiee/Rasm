using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Booleans;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Booleans")]
public class SolidBooleanBatchBenchmarks {
    private const double Radius = 500d;
    private const double Width = 102.5d;

    private RhinoBenchHost.Scope? _scope;
    private Seq<(Interval X, Interval Z)> _bricks;
    private Seq<int> _broken;
    private IO<Partial<SolidBooleanShapes>>? _difference;
    private Partial<SolidBooleanShapes>? _cut;
    private double _volume;

    [Params(150, 600)]
    public int Bricks { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare() {
        const double Length = 215d;
        const double Height = 65d;
        const double Joint = 10d;
        int columns = (int)double.Sqrt(Bricks * (Height + Joint) / (Length + Joint));
        _bricks = toSeq(Range(0, Bricks)).Map(index => {
            double x = (index % columns - (columns - 1) / 2d) * (Length + Joint);
            double z = (index / columns) * (Height + Joint);
            return (X: new Interval(x - Length / 2d, x + Length / 2d), Z: new Interval(z, z + Height));
        }).Strict();
        _broken = [Bricks / 3, Bricks - 1];
        _volume = _bricks.Map(static (brick, index) => (Brick: brick, Index: index)).Filter(row => !_broken.Exists(row.Index.Equals))
            .Sum(static row => (row.Brick.X.Length * row.Brick.Z.Length - Shared(row.Brick)) * Width);
        (_difference, _scope) = RhinoBenchHost.OpenSession(
            from bricks in _bricks.MapM(static brick => use(() => Brep.CreateFromBox(new Box(Plane.WorldXY, brick.X, new Interval(0d, Width), brick.Z))))
            from broken in IO.lift(() => _broken.Iter(index => ignore(bricks[index].Faces.Add(0))))
            from back in use(static () => Brep.CreateFromCylinder(
                new Cylinder(new Circle(new Plane(new Point3d(0d, 2d * Width, 0d), -Vector3d.YAxis), Radius), 3d * Width), capBottom: true, capTop: true))
            select new SolidBoolean(SetOperation.Difference).Attempt(ModelGrid.Model, new Operands<Brep>(bricks, Seq(back))), cancellationToken: Cancellation);
    }

    [Benchmark]
    public Partial<SolidBooleanShapes> Difference() => _cut = DigestValidator.Required(_scope).Run(DigestValidator.Required(_difference));

    [IterationCleanup]
    public void Verify() {
        using Partial<SolidBooleanShapes> cut = DigestValidator.Required(Interlocked.Exchange(ref _cut, value: null));
        Seq<int> whole = toSeq(Range(0, Bricks)).Filter(index => !_broken.Exists(index.Equals) && Reach(_bricks[index]) > Radius).Strict();
        DigestValidator.Require(nameof(Difference), cut.Refused.Map(static row => row.Source) == _broken
            && toSeq(cut.Made.Pieces.Filter(static piece => piece.Cutters.IsEmpty).Bind(static piece => piece.Sources).Order()) == whole
            && cut.Made.Values.ForAll(static piece => piece.IsSolid)
            && double.Abs(cut.Made.Values.Sum(static piece => piece.GetVolume()) - _volume) <= _volume * 1e-4d);
    }

    [GlobalCleanup]
    public void Release() {
        using Partial<SolidBooleanShapes>? remaining = Interlocked.Exchange(ref _cut, value: null);
        RhinoBenchHost.CloseSession(ref _scope);
    }

    private static double Reach((Interval X, Interval Z) brick)
        => double.Hypot(double.Clamp(0d, brick.X.T0, brick.X.T1), brick.Z.T0);

    private static double Shared((Interval X, Interval Z) brick) {
        const int Slices = 4096;
        double step = brick.X.Length / Slices;
        return toSeq(Range(0, Slices)).Sum(slice => {
            double x = brick.X.T0 + (slice + 0.5d) * step;
            double rise = double.Sqrt(double.Max(0d, Radius * Radius - x * x));
            return step * double.Clamp(rise - brick.Z.T0, 0d, brick.Z.Length);
        });
    }
}
