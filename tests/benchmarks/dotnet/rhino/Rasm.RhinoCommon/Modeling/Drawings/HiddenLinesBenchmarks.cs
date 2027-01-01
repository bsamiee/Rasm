using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Modeling.Drawings;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Benchmarks.Modeling.Drawings;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Drawings")]
public class HiddenLinesBenchmarks : RhinoBenchmark {
    private const int Courses = 16;

    private HiddenLines? _elevation;
    private HiddenLineShapes? _drawn;
    private Seq<Seq<DrawingSubject>> _walls;
    private int _turn;

    [Params(64, 256, 1_024)]
    public int Bricks { get; init; }

    [GlobalSetup]
    public void Prepare()
        => _ = Open(
            from brick in use(static () => Brep.CreateFromBox(new BoundingBox(0d, 0d, 0d, 215d, 65d, 102.5)))
            from view in use(static () => ViewportInfo.DefaultTop)
            from released in Scopes.Released(() => Interlocked.Exchange(ref _drawn, value: null)?.Dispose())
            select (Brick: brick, View: view), (held, cancellation) => {
                _turn = 0;
                Seq<DrawingSubject> wall = toSeq(Enumerable.Range(0, Bricks)).Map(index => new DrawingSubject(held.Brick) {
                    Xform = Transform.Translation(225d * (index / Courses) + (int.IsOddInteger(index % Courses) ? 112.5 : 0d), 75d * (index % Courses), 0d),
                }).Strict();
                DrawingSubject proud = wall[Bricks / 2] with { Xform = Transform.Translation(5d, 0d, 20d) * wall[Bricks / 2].Xform };
                _walls = [wall, toSeq(wall.Index().Select(row => row.Index == Bricks / 2 ? proud : row.Item)).Strict()];
                _elevation = new HiddenLines(held.View);
                _drawn = Run(_elevation.Run(ModelGrid.Model, wall), cancellation);
                _ = Run(Verify(), cancellation);
            });

    [Benchmark]
    public HiddenLineShapes Updated()
        => _drawn = RunScoped(DigestValidator.Required(_drawn).Updated(ModelGrid.Model, _walls[++_turn % 2]));

    private IO<Unit> Verify() {
        return (from walls in IO.lift(() => _walls[_turn % 2])
                from whole in Scopes.Acquired(DigestValidator.Required(_elevation).Run(ModelGrid.Model, walls))
                let drawn = DigestValidator.Required(_drawn)
                let brick = walls[Bricks / 2]
                let center = drawn.WorldToDrawing * brick.Xform * brick.Geometry.GetBoundingBox(accurate: true).Center
                let bounds = drawn.Lines.Filter(line => line.Subject == Bricks / 2 && line.Visibility is HiddenLineDrawingSegment.Visibility.Visible)
                    .Fold(BoundingBox.Empty, static (box, line) => BoundingBox.Union(box, line.Curve.GetBoundingBox(accurate: true)))
                from matched in IO.lift(() => DigestValidator.Require(nameof(Updated), bounds.IsValid
                    && double.Hypot(bounds.Center.X - center.X, bounds.Center.Y - center.Y) <= ModelGrid.Model.Absolute
                    && double.Abs(Visible(whole) - Visible(drawn)) <= Bricks * ModelGrid.Model.Absolute))
                select unit).Bracket();

        static double Visible(HiddenLineShapes shapes)
            => shapes.Lines.Filter(static line => line.Visibility is HiddenLineDrawingSegment.Visibility.Visible).Sum(static line => line.Curve.GetLength());
    }

    [GlobalCleanup]
    public void Release() => CloseSession(Verify());
}
