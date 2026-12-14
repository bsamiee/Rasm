using System.Runtime.CompilerServices;
using Rasm.UI.Hosting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Capture {

    // --- [TARGETS]

    private static readonly SKSurfaceProperties s_scaled = new(SKSurfacePropsFlags.UseDeviceIndependentFonts, SKPixelGeometry.Unknown);
    private static readonly ConditionalWeakTable<SKColorSpace, SKColorSpace> s_linear = new();
    private static readonly SKImageInfo s_document = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb());

    internal static SKSizeI Pixels(SKSize size, float scale) => SKRectI.Ceiling(SKRect.Create(size.Width * scale, size.Height * scale), outwards: true).Size;

    internal static SKImageInfo Info(SKSize size, float scale, bool extended, SKImageInfo format)
        => (extended ? new SKImageInfo(0, 0, SKColorType.RgbaF16, SKAlphaType.Premul, s_linear.GetOrAdd(format.ColorSpace ?? s_document.ColorSpace, static space => space.ToLinearGamma())) : format)
            .WithSize(Pixels(size, scale));

    // --- [RASTER]

    public static Fin<SKImage> Image(Host host, StyleSheet sheet, View node, float scale, Shaping shaping, SKImageInfo format)
        => Mount.Create(host, sheet, node, shaping).Bind(mount => {
            SKImageInfo info = Info(mount.Scene.Layout.Frame.Size, scale, mount.Scene.Extended, format);
            Fin<SKImage> image = Optional(SKSurface.Create(info, s_scaled)).ToFin(Fault.Of(UIReason.Refused, info)).Bind(surface => {
                using SKSurface owned = surface;
                owned.Canvas.Scale(scale);
                return Painted(owned.Canvas, mount, scale, format).Map(_ => owned.Snapshot());
            });
            mount.Scene.Outlines.Dispose();
            return image;
        });

    // --- [DOCUMENTS]

    public static IO<Unit> Pdf(Mount mount, Stream stream, SKDocumentPdfMetadata metadata, float scale)
        => IO.lift(() => {
            SKSize page = mount.Scene.Layout.Frame.Size;
            using SKDocument document = SKDocument.CreatePdf(stream, metadata with { RasterDpi = SKDocument.DefaultRasterDpi * scale });
            Fin<Unit> painted = Painted(document.BeginPage(page.Width, page.Height), mount, scale, s_document);
            document.EndPage();
            painted.Match(Succ: _ => document.Close(), Fail: _ => document.Abort());
            return painted;
        });

    public static IO<Unit> Svg(Mount mount, Stream stream)
        => IO.lift(() => {
            using SKCanvas canvas = SKSvgCanvas.Create(SKRect.Create(mount.Scene.Layout.Frame.Size), stream);
            return Painted(canvas, mount, 1f, s_document);
        });

    public static Fin<SKPicture> Picture(Mount mount, SKImageInfo format) {
        using SKPictureRecorder recorder = new();
        return Painted(recorder.BeginRecording(SKRect.Create(mount.Scene.Layout.Frame.Size), useRTree: true), mount, 1f, format).Map(_ => recorder.EndRecording());
    }

    // --- [DRAWING]

    private static Fin<Unit> Painted(SKCanvas canvas, Mount mount, float scale, SKImageInfo format) {
        SKImageInfo info = Info(mount.Scene.Layout.Frame.Size, scale, mount.Scene.Extended, format);
        using PaintCache cache = new(info, s_scaled, mount.Scene.Shaping, None);
        using SKRegion whole = new(info.Rect);
        return Painter.Paint(canvas, canvas.TotalMatrix, cache, mount, whole, mount.LastTick, None);
    }
}
