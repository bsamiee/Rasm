using System.Runtime.CompilerServices;
using SkiaSharp;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Composition(SKSize Size, params Seq<(Painting Painting, SKRect Frame, float Opacity)> Panes) {
    public Option<SKImage> Behind { get; init; }

    internal bool Extended => Panes.Exists(static pane => pane.Painting.Extended);
}

public sealed record Capture<T> where T : notnull {
    private readonly Func<Composition, float, IO<T>> _run;

    internal Capture(Func<Composition, float, IO<T>> run) => _run = run;

    public IO<T> Run(Composition composition, float scale) => _run(composition, scale);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Capture {

    // --- [TARGETS]

    private static readonly SKSurfaceProperties s_scaled = new(SKSurfacePropsFlags.UseDeviceIndependentFonts, SKPixelGeometry.Unknown);
    private static readonly ConditionalWeakTable<SKColorSpace, SKColorSpace> s_encoded = [];
    private static readonly SKImageInfo s_document = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb());

    internal static SKSizeI Pixels(SKSize size, float scale) => SKRectI.Ceiling(SKRect.Create(size.Width * scale, size.Height * scale), outwards: true).Size;

    internal static SKImageInfo Info(SKSize size, float scale, bool extended, SKImageInfo format)
        => (extended ? format.WithColorType(SKColorType.RgbaF16).WithAlphaType(SKAlphaType.Premul) : format)
            .WithColorSpace(s_encoded.GetOrAdd(format.ColorSpace ?? s_document.ColorSpace, static space => space.GammaIsLinear ? space.ToSrgbGamma() : space))
            .WithSize(Pixels(size, scale));

    // --- [OUTPUTS]

    public static Capture<SKImage> Image(SKImageInfo format) => new((composition, scale) => IO.lift(() => Imaged(composition, scale, Info(composition.Size, scale, composition.Extended, format))));

    public static Capture<SKPicture> Picture(SKImageInfo format) => new((composition, scale) => IO.lift(() => Pictured(composition, scale, Info(composition.Size, scale, composition.Extended, format))));

    public static Capture<Unit> Pdf(Stream stream, SKDocumentPdfMetadata metadata) => new((composition, scale) => IO.lift(() => Documented(composition, scale, stream, metadata)));

    public static Capture<Unit> Svg(Stream stream) => new((composition, scale) => IO.lift(() => Vectored(composition, stream)));

    private static Fin<SKImage> Imaged(Composition composition, float scale, SKImageInfo info) {
        using SKSurface? surface = SKSurface.Create(info, s_scaled);
        return Optional(surface).ToFin(Fault.Of(UIReason.Refused, info)).Bind(owned => Snapped(owned, composition, scale, info));
    }

    private static Fin<SKImage> Snapped(SKSurface surface, Composition composition, float scale, SKImageInfo info) {
        surface.Canvas.Scale(scale);
        return Composed(surface.Canvas, composition, scale, info).Map(_ => surface.Snapshot());
    }

    private static Fin<SKPicture> Pictured(Composition composition, float scale, SKImageInfo info) {
        using SKPictureRecorder recorder = new();
        return Composed(recorder.BeginRecording(SKRect.Create(composition.Size), useRTree: true), composition, scale, info).Map(_ => recorder.EndRecording());
    }

    private static Fin<Unit> Documented(Composition composition, float scale, Stream stream, SKDocumentPdfMetadata metadata) {
        using SKDocument document = SKDocument.CreatePdf(stream, metadata with { RasterDpi = SKDocument.DefaultRasterDpi * scale });
        Fin<Unit> painted = Composed(document.BeginPage(composition.Size.Width, composition.Size.Height), composition, scale, Info(composition.Size, scale, composition.Extended, s_document));
        document.EndPage();
        painted.Match(Succ: _ => document.Close(), Fail: _ => document.Abort());
        return painted;
    }

    private static Fin<Unit> Vectored(Composition composition, Stream stream) {
        using SKCanvas canvas = SKSvgCanvas.Create(SKRect.Create(composition.Size), stream);
        return Composed(canvas, composition, 1f, Info(composition.Size, 1f, composition.Extended, s_document));
    }

    // --- [DRAWING]

    private static Fin<Unit> Composed(SKCanvas canvas, Composition composition, float scale, SKImageInfo info)
        => new PaintCache(new PaintDevice.Raster(), info, s_scaled).Using(cache => composition.Panes.Traverse(pane => Placed(canvas, cache, composition, pane, scale)).As().Map(static _ => unit));

    private static Fin<Unit> Placed(SKCanvas canvas, PaintCache cache, Composition composition, (Painting Painting, SKRect Frame, float Opacity) pane, float scale) {
        using SKAutoCanvasRestore placed = new(canvas);
        canvas.Translate(pane.Frame.Location);
        cache.Opacity(pane.Opacity, None).Iter(paint => canvas.SaveLayer(new SKCanvasSaveLayerRec { Paint = paint, Flags = cache.Precision }));
        Backdrops.Drawn(canvas, cache, composition, pane.Painting, pane.Frame, scale);
        return Painter.Painted(canvas, cache, pane.Painting);
    }
}
