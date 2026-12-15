using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Hosting;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PainterRegime {
    Frame = 0,
    Region = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rendering")]
public class PainterBenchmarks {
    private SceneHost? _scene;
    private IO<SKSurface>? _redraw;
    private ulong _expected;

    [ParamsAllValues]
    public PainterRegime Damage { get; init; }

    [Params(1f, 2f)]
    public float Scale { get; init; }

    [Params(12, 40)]
    public int Rows { get; init; }

    [GlobalSetup]
    public void Prepare() {
        View original = MountFixtures.List(Rows, TextCorpus.MixedBidi);
        View next = MountFixtures.List(Rows, TextCorpus.MixedBidi, Damage switch { PainterRegime.Frame => Rows, PainterRegime.Region => 1 });
        SceneHost scene = MountFixtures.Opened(MountFixtures.Host(Rows, MountFixtures.Persian), original);
        _scene = scene;
        IO<SKSurface> Draw(View view)
            => from shown in scene.Show(view)
               from surface in scene.Paint(Scale)
               from raster in IO.lift(surface.ToFin(Error.New("Missing raster.")))
               select raster;
        _redraw = Draw(next).Bind(_ => Draw(original));
        _expected = Digest();
    }

    [Benchmark(OperationsPerInvoke = 2)]
    public SKSurface Redraw() => ProceduralFixtures.Required(_redraw).Run();

    [GlobalCleanup]
    public void Verify() {
        using SceneHost scene = ProceduralFixtures.Required(_scene);
        DigestValidator.RequireEqual(nameof(Redraw), _expected, Digest());
    }

    private ulong Digest() {
        using SKPixmap pixels = Redraw().PeekPixels();
        DigestValidator.RequireEqual(nameof(Rows), (int)(ProceduralFixtures.Required(_scene).Current.Map(static mount => mount.Host.Size.Height).IfNone(0f) * Scale), pixels.Height);
        return MountFixtures.Digest(nameof(Redraw), pixels);
    }
}
