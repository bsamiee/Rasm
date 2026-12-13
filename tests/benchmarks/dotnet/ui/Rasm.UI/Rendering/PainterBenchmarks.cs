using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Rendering;

using NodaTime;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PainterRegime {
    Frame = 0,
    Region = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Rendering")]
public class PainterBenchmarks {
    private EnvIO? _scope;
    private SKSurface? _surface;
    private Func<Fin<Unit>>? _paint;
    private ulong _expected;

    [ParamsAllValues]
    public PainterRegime Damage { get; init; }

    [Params(1f, 2f)]
    public float Scale { get; init; }

    [GlobalSetup]
    public void Prepare() {
        Mount mount = MountFixtures.Mounted(40, TextCorpus.MixedBidi);
        SKMatrix transform = SKMatrix.CreateScale(Scale, Scale);
        SKImageInfo info = Capture.Info(mount.Scene.Layout.Frame.Size, Scale, mount.Scene.Extended, MountFixtures.Format);
        SKRectI damage = Damage switch {
            PainterRegime.Frame => info.Rect,
            PainterRegime.Region => SKRectI.Ceiling(transform.MapRect(MountFixtures.Row(mount, 7u)), outwards: true),
        };
        _scope = EnvIO.New(token: CancellationToken.None);
        try {
            (SKSurface surface, PaintCache cache, SKRegion region) = (
                from canvas in use(() => SKSurface.Create(info))
                from paints in use(() => new PaintCache(info, canvas.SurfaceProperties, MountFixtures.Shaping, None))
                from damaged in use(() => new SKRegion(damage))
                select (canvas, paints, damaged)).Run(_scope);
            _surface = surface;
            _paint = () => Painter.Paint(surface.Canvas, transform, cache, mount, region, Duration.Zero, None);
            _expected = Digest();
        } catch {
            _scope.Dispose();
            throw;
        }
    }

    [Benchmark]
    public Fin<Unit> Paint() => ProceduralFixtures.Required(_paint)();

    [GlobalCleanup]
    public void Verify() {
        using EnvIO scope = ProceduralFixtures.Required(_scope);
        DigestValidator.RequireEqual(nameof(Paint), _expected, Digest());
    }

    private ulong Digest() {
        Paint().ThrowIfFail();
        using SKPixmap pixels = ProceduralFixtures.Required(_surface).PeekPixels();
        return MountFixtures.Digest(nameof(Paint), pixels);
    }
}
