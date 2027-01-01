using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Skia.Benchmarks.Sessions;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using SkiaSharp;

namespace Rasm.Skia.Benchmarks.Rendering;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum PaintRegime {
    FullPane = 0,
    OneRow = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Rendering))]
public class PaneRendererBenchmarks : MountedPanel {
    private static SKImageInfo RasterFormat { get; } = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb());

    private SKSurfaceProperties? _properties;
    private SKSurface? _surface;
    private PaneRenderer? _renderer;
    private IO<Unit>? _paint;

    [Params(40, 160, 640)]
    public int Rows { get; init; }

    [ParamsAllValues]
    public PaintRegime Regime { get; init; }

    private protected override Action Begin(Mount mount) {
        (Mount shown, SKRect row) = Target(mount, Rows);
        Painting painting = shown.Panes.Head.Map(static pane => pane.Painting).IfNone(static () => throw new InvalidDataException("The queue pane was not mounted."));
        SKSurfaceProperties properties = new(SKPixelGeometry.Unknown);
        _properties = properties;
        SKImageInfo format = RasterFormat.WithSize(ViewRenderer.Pixels(Viewport, 1f));
        SKSurface surface = SKSurface.Create(format, properties)
            ?? throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture,
                $"Skia could not allocate a {format.Width} × {format.Height} raster surface."));
        _surface = surface;
        PaneRenderer renderer = new(new PaintDevice.Raster(), format, properties);
        _renderer = renderer;
        SKCanvas canvas = surface.Canvas;
        renderer.Render(canvas, painting, PaneBackdrop.Empty, Some(Seq<SKRect>())).Run().Dispose();
        ulong full = PixelDigest(surface);
        Seq<SKRect> damage = Regime switch {
            PaintRegime.FullPane => [],
            PaintRegime.OneRow => [row],
        };
        _paint = renderer.Render(canvas, painting, PaneBackdrop.Empty, Some(damage)).Map(static lease => fun(lease.Dispose)());
        ulong erased = EraseRow(surface, row);
        _ = Draw();
        ulong expected = PixelDigest(surface);
        DigestValidator.Require(nameof(Draw), expected != erased);
        DigestValidator.RequireEqual(nameof(Draw), full, expected);
        return () => {
            DigestValidator.Require(nameof(Draw), EraseRow(surface, row) != expected);
            _ = Draw();
            DigestValidator.RequireEqual(nameof(Draw), expected, PixelDigest(surface));
        };
    }

    [Benchmark]
    public Unit Draw() => DigestValidator.Required(_paint).Run();

    private static ulong EraseRow(SKSurface surface, SKRect row) {
        SKCanvas canvas = surface.Canvas;
        using (new SKAutoCanvasRestore(canvas)) {
            canvas.ClipRect(row);
            canvas.Clear(SKColors.Transparent);
        }

        return PixelDigest(surface);
    }

    private static ulong PixelDigest(SKSurface surface) {
        using SKPixmap pixels = surface.PeekPixels();
        return DigestValidator.HashSpan(pixels.GetPixelSpan());
    }

    protected override void Dispose(bool disposing) {
        using PaneRenderer? renderer = disposing ? Interlocked.Exchange(ref _renderer, value: null) : null;
        using SKSurface? surface = disposing ? Interlocked.Exchange(ref _surface, value: null) : null;
        using SKSurfaceProperties? properties = disposing ? Interlocked.Exchange(ref _properties, value: null) : null;
        base.Dispose(disposing);
    }
}
