using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Benchmarks.Mounting;
using Rasm.UI.Hosting;
using Rasm.UI.Mounting;
using Rasm.UI.Rendering;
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
    private Mount? _mount;
    private Painter? _painter;
    private SKSurface? _surface;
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
        View view = MountFixtures.List(Rows, TextCorpus.MixedBidi);
        Seq<PaneContent> original = [MountFixtures.Content(view)];
        Seq<PaneContent> next = [MountFixtures.Content(MountFixtures.List(Rows, TextCorpus.MixedBidi, Damage switch { PainterRegime.Frame => Rows, PainterRegime.Region => 1 }))];
        (Mount mount, Output shown) = MountFixtures.Mounted(MountFixtures.Staged(Rows), MountFixtures.Solved(MountFixtures.Appearance(MountFixtures.Persian)), view);
        Painter painter = new(new PaintDevice.Raster(), MountFixtures.Format, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        SKSurface surface = SKSurface.Create(MountFixtures.Format.WithSize(Capture.Pixels(mount.Stage.Bounds.Size, Scale)));
        _painter = painter;
        _surface = surface;
        surface.Canvas.Scale(Scale);
        IO<Unit> Drawn(Output output)
            => toSeq(output.Changes.OfType<PaneChange.Painted>()).Traverse(painted => painter.Draw(surface.Canvas, painted.Painting, painted.Damage)).As().Map(static _ => unit);
        _mount = mount;
        _redraw = from changed in IO.lift(() => mount.Show(next, NodaTime.Duration.Zero))
                  from painted in Drawn(changed.Output)
                  from restored in IO.lift(() => changed.Next.Show(original, NodaTime.Duration.Zero))
                  from repainted in Drawn(restored.Output)
                  select surface;
        Drawn(shown).Run();
        _expected = Digest();
    }

    [Benchmark(OperationsPerInvoke = 2)]
    public SKSurface Redraw() => ProceduralFixtures.Required(_redraw).Run();

    [GlobalCleanup]
    public void Verify() {
        using Painter painter = ProceduralFixtures.Required(_painter);
        using SKSurface surface = ProceduralFixtures.Required(_surface);
        DigestValidator.RequireEqual(nameof(Redraw), _expected, Digest());
    }

    private ulong Digest() {
        using SKPixmap pixels = Redraw().PeekPixels();
        DigestValidator.RequireEqual(nameof(Rows), (int)(ProceduralFixtures.Required(_mount).Stage.Bounds.Height * Scale), pixels.Height);
        return MountFixtures.Digest(nameof(Redraw), pixels);
    }
}
