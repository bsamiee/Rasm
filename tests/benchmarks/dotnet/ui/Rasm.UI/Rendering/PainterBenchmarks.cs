using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.UI.Benchmarks.Mounting;
using Rasm.UI.Input;
using Rasm.UI.Mounting;
using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.UI.Benchmarks.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PaintRegime {
    FullPane = 0,
    OneRow = 1,
    LiveRow = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Rendering))]
public class PainterBenchmarks : IDisposable {
    private const uint TargetRow = 6u;

    private MountedPanel? _panel;
    private SKSurfaceProperties? _properties;
    private SKSurface? _surface;
    private Painter? _painter;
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
            Mount opened = panel.Mount.Show(MountedPanel.Queue(MountedPanel.RenderQueue(Rows, TextScript.MixedBidi)), NodaTime.Duration.Zero).ThrowIfFail().Next;
            _row = MountedPanel.Row(opened, TargetRow).Frame;
            Mount mount = Regime switch {
                PaintRegime.FullPane or PaintRegime.OneRow => opened,
                PaintRegime.LiveRow => opened
                    .Receive(MountedPanel.Pane, new InputEvent.Hover(Some(new SKPoint(_row.MidX, _row.MidY))), NodaTime.Duration.FromSeconds(5)).Next
                    .Advance(NodaTime.Duration.FromMilliseconds(5_070)).Next,
            };
            Painting painting = mount.Panes.Head.Map(static pane => pane.Painting).IfNone(static () => throw new InvalidDataException("The queue pane was not mounted."));
            DigestValidator.Require(nameof(Draw), Regime is not PaintRegime.LiveRow
                || painting.Tones.Values.Any(static tones => tones.Values.Any(static weight => weight is > 0f and < 1f)));
            SKSurfaceProperties properties = new(SKPixelGeometry.Unknown);
            _properties = properties;
            SKImageInfo format = MountedPanel.RasterFormat.WithSize(Composition.Pixels(size, 1f));
            SKSurface surface = SKSurface.Create(format, properties);
            _surface = surface;
            Painter painter = new(new PaintDevice.Raster(), format, properties);
            _painter = painter;
            SKCanvas canvas = surface.Canvas;
            _ = painter.Draw(canvas, painting, []).Run();
            ulong full = PixelDigest(surface);
            Seq<SKRect> damage = Regime switch {
                PaintRegime.FullPane => [],
                PaintRegime.OneRow or PaintRegime.LiveRow => [_row],
            };
            _paint = painter.Draw(canvas, painting, damage);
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
        using Painter? painter = disposing ? Interlocked.Exchange(ref _painter, value: null) : null;
        using SKSurface? surface = disposing ? Interlocked.Exchange(ref _surface, value: null) : null;
        using SKSurfaceProperties? properties = disposing ? Interlocked.Exchange(ref _properties, value: null) : null;
        using MountedPanel? panel = disposing ? Interlocked.Exchange(ref _panel, value: null) : null;
    }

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
}
