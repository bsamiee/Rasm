using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Layout", "Typography")]
public class SceneHostBenchmarks {
    private SceneHost? _scene;
    private SKSize _expected;

    [ParamsAllValues]
    public TextCorpus Script { get; init; }

    [Params(12, 120)]
    public int Rows { get; init; }

    [Params(360, 1_280)]
    public int Width { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Seq<Seq<View>> cells = toSeq(Range(0, Rows)).Map(index => Seq<View>(
            new View.Text([ProceduralFixtures.CreateTextCorpus(24, Script, (uint)index + 1)]),
            new View.Text([ProceduralFixtures.CreateTextCorpus(256, Script, (uint)index + 101)]))).Strict();
        _scene = MountFixtures.Opened(MountFixtures.Host(Rows, MountFixtures.Culture(Script)), new View.Grid(new Tracks([Sizing.Grow.Unit, Sizing.Grow.Unit]), cells));
        _expected = Preferred();
        DigestValidator.Require(nameof(Preferred), _expected is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity });
    }

    [Benchmark]
    public SKSize Preferred() => ProceduralFixtures.Required(_scene).Preferred(new SKSize(Width, Rows * 200f)).IfNone(static () => throw new InvalidOperationException());

    [GlobalCleanup]
    public void Verify() {
        using SceneHost scene = ProceduralFixtures.Required(_scene);
        DigestValidator.RequireEqual(nameof(Preferred), _expected, Preferred());
    }
}
