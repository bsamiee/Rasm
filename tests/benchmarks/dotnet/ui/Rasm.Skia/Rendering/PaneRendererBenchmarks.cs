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
public class PaneRendererBenchmarks : IDisposable {
    private const uint TargetRow = 6u;

    private MountedPanel? _panel;
    private SKSurfaceProperties? _properties;
    private SKSurface? _surface;
    private PaneRenderer? _renderer;
    private IO<Unit>? _paint;
    private SKRect _row;
    private ulong _expected;

    [Params(40, 160, 640)]
    public int Rows { get; init; }

    [ParamsAllValues]
    public PaintRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            SKSize size = MountedPanel.Viewport;
            MountedPanel panel = MountedPanel.Open(TextScript.MixedBidi, size);
            _panel = panel;
            Mount mount = panel.Mount.Show(MountedPanel.Queue(MountedPanel.RenderQueue(Rows, TextScript.MixedBidi)), NodaTime.Duration.Zero).ThrowIfFail().Next;
            _row = MountedPanel.Row(mount, TargetRow).Frame;
            Painting painting = mount.Panes.Head.Map(static pane => pane.Painting).IfNone(static () => throw new InvalidDataException("The queue pane was not mounted."));
            SKSurfaceProperties properties = new(SKPixelGeometry.Unknown);
            _properties = properties;
            SKImageInfo format = MountedPanel.RasterFormat.WithSize(ViewRenderer.Pixels(size, 1f));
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
                PaintRegime.OneRow => [_row],
            };
            _paint = renderer.Render(canvas, painting, PaneBackdrop.Empty, Some(damage)).Map(static lease => fun(lease.Dispose)());
            ulong erased = EraseRow(surface, _row);
            _ = Draw();
            _expected = PixelDigest(surface);
            DigestValidator.Require(nameof(Draw), _expected != erased);
            DigestValidator.RequireEqual(nameof(Draw), full, _expected);
        } catch {
            Dispose();
            throw;
        }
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

    [GlobalCleanup]
    public void Verify() {
        try {
            SKSurface surface = DigestValidator.Required(_surface);
            DigestValidator.Require(nameof(Draw), EraseRow(surface, _row) != _expected);
            _ = Draw();
            DigestValidator.RequireEqual(nameof(Draw), _expected, PixelDigest(surface));
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using PaneRenderer? renderer = disposing ? Interlocked.Exchange(ref _renderer, value: null) : null;
        using SKSurface? surface = disposing ? Interlocked.Exchange(ref _surface, value: null) : null;
        using SKSurfaceProperties? properties = disposing ? Interlocked.Exchange(ref _properties, value: null) : null;
        using MountedPanel? panel = disposing ? Interlocked.Exchange(ref _panel, value: null) : null;
    }
}
