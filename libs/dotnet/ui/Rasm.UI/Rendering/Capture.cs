using System.Runtime.CompilerServices;
using SkiaSharp;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Composition(SKSize Size, params Seq<(Painting Painting, SKRect Frame, float Opacity)> Panes) {
    public Option<SKImage> Behind { get; init; }
}

public sealed record Capture<T> where T : notnull {
    private readonly Func<Composition, float, Fin<T>> _drawn;

    internal Capture(Func<Composition, float, Fin<T>> drawn) => _drawn = drawn;

    public IO<T> Run(Composition composition, float scale) => IO.lift(() => _drawn(composition, scale));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Capture {

    // --- [TARGETS]

    private static readonly SKSurfaceProperties s_scaled = new(SKSurfacePropsFlags.UseDeviceIndependentFonts, SKPixelGeometry.Unknown);
    private static readonly ConditionalWeakTable<SKColorSpace, SKColorSpace> s_encoded = [];
    private static readonly SKSamplingOptions s_sampling = new(SKFilterMode.Linear);
    private static readonly SKImageInfo s_document = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb());

    internal static SKSizeI Pixels(SKSize size, float scale) => SKRectI.Ceiling(SKRect.Create(size.Width * scale, size.Height * scale), outwards: true).Size;

    private static SKImageInfo Info(Composition composition, float scale, SKImageInfo format)
        => (composition.Panes.Exists(static pane => pane.Painting.Extended) ? format.WithColorType(SKColorType.RgbaF16).WithAlphaType(SKAlphaType.Premul) : format)
            .WithColorSpace(s_encoded.GetOrAdd(format.ColorSpace ?? s_document.ColorSpace, static space => space.GammaIsLinear ? space.ToSrgbGamma() : space))
            .WithSize(Pixels(composition.Size, scale));

    // --- [OUTPUTS]

    public static Capture<SKImage> Image(SKImageInfo format) => new((composition, scale) => Imaged(composition, scale, Info(composition, scale, format)));

    public static Capture<SKPicture> Picture(SKImageInfo format) => new((composition, scale) => Pictured(composition, scale, Info(composition, scale, format)));

    public static Capture<Unit> Pdf(Stream stream, SKDocumentPdfMetadata metadata) => new((composition, scale) => Documented(composition, scale, stream, metadata));

    public static Capture<Unit> Svg(Stream stream) => new((composition, scale) => Vectored(composition, scale, stream));

    private static Fin<SKImage> Imaged(Composition composition, float scale, SKImageInfo info) {
        using SKSurface? surface = SKSurface.Create(info, s_scaled);
        return Optional(surface).ToFin(Fault.Of(UIReason.Refused, info)).Bind(owned => Scaled(owned.Canvas, composition, scale, info).Map(_ => owned.Snapshot()));
    }

    private static Fin<SKPicture> Pictured(Composition composition, float scale, SKImageInfo info) {
        using SKPictureRecorder recorder = new();
        return Scaled(recorder.BeginRecording(info.Rect, useRTree: true), composition, scale, info).Map(_ => recorder.EndRecording());
    }

    private static Fin<Unit> Documented(Composition composition, float scale, Stream stream, SKDocumentPdfMetadata metadata) {
        using SKDocument document = SKDocument.CreatePdf(stream, metadata with { RasterDpi = SKDocument.DefaultRasterDpi * scale });
        SKCanvas page = document.BeginPage(composition.Size.Width, composition.Size.Height);
        Fin<Unit> painted = Composed(composition, Info(composition, scale, s_document), (cache, pane) => Placed(page, cache, composition, pane, scale));
        document.EndPage();
        painted.Match(Succ: _ => document.Close(), Fail: _ => document.Abort());
        return painted;
    }

    private static Fin<Unit> Vectored(Composition composition, float scale, Stream stream) {
        using SKCanvas canvas = SKSvgCanvas.Create(SKRect.Create(composition.Size), stream);
        SKImageInfo info = Info(composition, scale, s_document);
        return Composed(composition, info, (cache, pane) => cache.Opacity(pane.Opacity, None).IsSome || cache.Isolation(pane.Painting).IsSome
            ? Imaged(composition with { Panes = [pane] }, scale, info).Map(flat => flat.Using(held => fun(() => canvas.DrawImage(held, SKRect.Create(composition.Size), s_sampling))()))
            : Placed(canvas, cache, composition, pane, scale));
    }

    // --- [DRAWING]

    private static Fin<Unit> Scaled(SKCanvas canvas, Composition composition, float scale, SKImageInfo info) {
        canvas.Scale(scale);
        return Composed(composition, info, (cache, pane) => Placed(canvas, cache, composition, pane, scale));
    }

    private static Fin<Unit> Composed(Composition composition, SKImageInfo info, Func<PaintCache, (Painting Painting, SKRect Frame, float Opacity), Fin<Unit>> place) {
        using PaintCache cache = new(new PaintDevice.Raster(), info, s_scaled);
        return composition.Panes.Traverse(pane => place(cache, pane)).As().Map(static _ => unit);
    }

    private static Fin<Unit> Placed(SKCanvas canvas, PaintCache cache, Composition composition, (Painting Painting, SKRect Frame, float Opacity) pane, float scale) {
        using SKAutoCanvasRestore placed = new(canvas);
        canvas.Translate(pane.Frame.Location);
        cache.Opacity(pane.Opacity, None).Iter(paint => canvas.SaveLayer(new SKCanvasSaveLayerRec { Paint = paint, Flags = cache.Precision }));
        Backdrops.Drawn(canvas, new PaintPass(cache, pane.Painting), composition, pane.Frame, scale);
        cache.Isolation(pane.Painting).Iter(layer => canvas.SaveLayer(in layer));
        return Painter.Painted(canvas, cache, pane.Painting);
    }
}
