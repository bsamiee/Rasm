using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Booleans;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Booleans")]
public class GeometryBooleanBatchBenchmarks : GeometryBenchmark<BooleanShapes<Brep>> {
    private const double Radius = 500d;
    private const double Width = 102.5d;

    private Seq<Box> _bricks;
    private Seq<int> _broken;
    private double _volume;

    [Params(150, 600)]
    public int Bricks { get; init; }

    [GlobalSetup]
    public void Prepare() {
        const double Length = 215d;
        const double Height = 65d;
        const double Joint = 10d;
        int columns = (int)double.Sqrt(Bricks * (Height + Joint) / (Length + Joint));
        _bricks = toSeq(Range(0, Bricks)).Map(index => {
            double x = (index % columns - (columns - 1) / 2d) * (Length + Joint);
            double z = index / columns * (Height + Joint);
            return new Box(Plane.WorldXY, new Interval(x - Length / 2d, x + Length / 2d), new Interval(0d, Width), new Interval(z, z + Height));
        }).Strict();
        _broken = [Bricks / 3, Bricks - 1];
        _volume = _bricks.Map(static (brick, index) => (Brick: brick, Index: index)).Filter(row => !_broken.Exists(row.Index.Equals))
            .Sum(static row => (row.Brick.X.Length * row.Brick.Z.Length - Shared(row.Brick)) * Width);
        PrepareWork(
            from bricks in _bricks.MapM(static brick => use(() => Brep.CreateFromBox(brick)))
            from broken in IO.lift(() => _broken.Iter(index => ignore(bricks[index].Faces.Add(0))))
            from back in use(static () => Brep.CreateFromCylinder(
                new Cylinder(new Circle(new Plane(new Point3d(0d, 2d * Width, 0d), -Vector3d.YAxis), Radius), 3d * Width), capBottom: true, capTop: true))
            select new GeometryBoolean(SetOperation.Difference).Attempt<Brep>(ModelGrid.Model, new Operands([.. bricks], [back])));
    }

    [Benchmark]
    public BooleanShapes<Brep> Difference() => Measure();

    private static double Shared(Box brick) {
        const int Slices = 4096;
        double step = brick.X.Length / Slices;
        return toSeq(Range(0, Slices)).Sum(slice => {
            double x = brick.X.T0 + (slice + 0.5d) * step;
            double rise = double.Sqrt(double.Max(0d, Radius * Radius - x * x));
            return step * double.Clamp(rise - brick.Z.T0, 0d, brick.Z.Length);
        });
    }

    private static double Reach(Box brick)
        => double.Hypot(double.Clamp(0d, brick.X.T0, brick.X.T1), brick.Z.T0);

    private protected override void Validate(BooleanShapes<Brep> result) {
        Seq<int> whole = toSeq(Range(0, Bricks)).Filter(index => !_broken.Exists(index.Equals) && Reach(_bricks[index]) > Radius).Strict();
        DigestValidator.Require(nameof(Difference), result.Refused.Bind(static row => row.At) == _broken
            && toSeq(result.Pieces.Filter(static piece => piece.Cutters.IsEmpty).Bind(static piece => piece.Sources).Order()) == whole
            && result.Pieces.ForAll(row => row.Piece.IsSolid && row.Sources is [var source] && !_broken.Exists(source.Equals) && Contains(_bricks[source], row.Piece))
            && double.Abs(result.Values.Sum(static piece => piece.GetVolume()) - _volume) <= _volume * 1e-4d);

        static bool Contains(Box source, Brep piece) {
            BoundingBox bounds = source.BoundingBox;
            bounds.Inflate(ModelGrid.Model.Absolute);
            return bounds.Contains(piece.GetBoundingBox(accurate: true));
        }
    }
}
