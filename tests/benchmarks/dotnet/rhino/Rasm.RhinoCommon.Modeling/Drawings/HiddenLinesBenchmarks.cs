using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Modeling.Benchmarks.Drawings;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Drawings")]
public class HiddenLinesBenchmarks {
    private const int Courses = 16;

    private RhinoBenchHost.Scope? _scope;
    private HiddenLines? _elevation;
    private HiddenLineShapes? _drawn;
    private Seq<Seq<DrawingSubject>> _walls;
    private int _turn;

    [Params(64, 256, 1_024)]
    public int Bricks { get; init; }

    [BenchmarkCancellation]
    public CancellationToken Cancellation { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _scope = RhinoBenchHost.OpenSession(
            from brick in use(static () => Brep.CreateFromBox(new BoundingBox(0d, 0d, 0d, 215d, 65d, 102.5)))
            from view in use(static () => ViewportInfo.DefaultTop)
            select (Brick: brick, View: view), (held, cancellation) => {
                Seq<DrawingSubject> wall = toSeq(Enumerable.Range(0, Bricks)).Map(index => new DrawingSubject(held.Brick) {
                    Xform = Transform.Translation(225d * (index / Courses) + (int.IsOddInteger(index % Courses) ? 112.5 : 0d), 75d * (index % Courses), 0d),
                }).Strict();
                DrawingSubject proud = wall[Bricks / 2] with { Xform = Transform.Translation(5d, 0d, 20d) * wall[Bricks / 2].Xform };
                _walls = [wall, toSeq(wall.Index().Select(row => row.Index == Bricks / 2 ? proud : row.Item)).Strict()];
                _elevation = new HiddenLines(held.View);
                _drawn = RhinoBenchHost.Run(_elevation.Run(ModelGrid.Model, wall), cancellation);
                Verify(cancellation);
            }, Cancellation).Scope;

    [Benchmark]
    public HiddenLineShapes Updated()
        => _drawn = DigestValidator.Required(_scope).Run(DigestValidator.Required(_drawn).Updated(ModelGrid.Model, _walls[++_turn % 2]));

    [GlobalCleanup]
    public void Release() {
        Verify(CancellationToken.None);
        using HiddenLineShapes? remaining = Interlocked.Exchange(ref _drawn, value: null);
        RhinoBenchHost.CloseSession(ref _scope);
    }

    private void Verify(CancellationToken cancellation) {
        using HiddenLineShapes whole = RhinoBenchHost.Run(DigestValidator.Required(_elevation).Run(ModelGrid.Model, _walls[_turn % 2]), cancellation);
        DigestValidator.Require(nameof(Updated), double.Abs(Visible(whole) - Visible(DigestValidator.Required(_drawn))) <= Bricks * ModelGrid.Model.Absolute);

        static double Visible(HiddenLineShapes shapes)
            => shapes.Values.Zip(shapes.Lines).Filter(static row => row.Second.Visibility is HiddenLineDrawingSegment.Visibility.Visible).Sum(static row => row.First.GetLength());
    }
}
