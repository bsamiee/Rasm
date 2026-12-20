using System.Runtime.CompilerServices;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Plotting;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CompositionPane(Painting Painting, SKRect Frame, float Opacity) {
    public Option<SKRect> Clip { get; init; }
}

public sealed record Composition {

    // --- [TARGETS]

    private static readonly SKSurfaceProperties s_scaled = new(SKSurfacePropsFlags.UseDeviceIndependentFonts, SKPixelGeometry.Unknown);
    private static readonly ConditionalWeakTable<SKColorSpace, SKColorSpace> s_encoded = [];
    private static readonly ConditionalWeakTable<SKColorSpace, SKColorSpace> s_linear = [];
    private static readonly SKSamplingOptions s_sampling = new(SKFilterMode.Linear);
    private static readonly SKImageInfo s_document = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul);

    public Composition(SKSize size, params Seq<(Painting Painting, SKRect Frame, float Opacity)> panes)
        : this(size, panes.Map(static pane => new CompositionPane(pane.Painting, pane.Frame, pane.Opacity)).Strict()) { }

    private Composition(SKSize size, Seq<CompositionPane> layers) => (Size, Panes) = (size, layers);

    public SKSize Size { get; init; }
    public Seq<CompositionPane> Panes { get; init; }
    public Option<SKImage> Behind { get; init; }
    public bool Linear { get; init; }

    public static Composition Mounted(SKSize size, Seq<MountedPane> panes, SKPoint origin = default)
        => new(size, panes.Map(pane => new CompositionPane(pane.Painting, Offset(pane.Frame, origin), pane.Opacity) { Clip = Offset(pane.Clip, origin) }).Strict());

    internal static SKSizeI Pixels(SKSize size, float scale)
        => size is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity }
            && scale is > 0f and < float.PositiveInfinity
            && size.Width * scale is < int.MaxValue and var width
            && size.Height * scale is < int.MaxValue and var height
            ? SKRectI.Ceiling(SKRect.Create(width, height), outwards: true).Size
            : SKSizeI.Empty;

    private SKImageInfo Format(SKImageInfo format, SKSizeI pixels) {
        Option<CompositionPane> extendedPane = Panes.Find(static pane => pane.Painting.Extended);
        bool extended = extendedPane.IsSome
            || Behind.Exists(static image => image.ColorType is SKColorType.RgbaF16 or SKColorType.RgbaF32 || image.ColorSpace is { IsSrgb: false });
        SKColorSpace sourceSpace = (Optional(format.ColorSpace)
            || extendedPane.Map(static pane => SkiaColors.SpaceOf(pane.Painting.Gamut))
            || Panes.Map(static pane => SkiaColors.SpaceOf(pane.Painting.Gamut)).Find(static space => !space.IsSrgb)
            || Behind.Bind(static image => Optional(image.ColorSpace).Filter(static space => !space.IsSrgb)))
            .IfNone(SkiaColors.Srgb);
        SKColorSpace targetSpace = Linear
            ? s_linear.GetOrAdd(sourceSpace, static space => space.GammaIsLinear ? space : space.ToLinearGamma())
            : s_encoded.GetOrAdd(sourceSpace, static space => space.GammaIsLinear ? space.ToSrgbGamma() : space);
        SKImageInfo precise = extended || Linear
            ? format.WithColorType(format.ColorType is SKColorType.RgbaF32 ? SKColorType.RgbaF32 : SKColorType.RgbaF16).WithAlphaType(SKAlphaType.Premul)
            : format.ColorType is SKColorType.Unknown ? format.WithColorType(s_document.ColorType).WithAlphaType(SKAlphaType.Premul) : format;
        return precise.WithColorSpace(targetSpace).WithSize(pixels);
    }

    // --- [OUTPUTS]

    public IO<SKImage> Image(SKImageInfo format, float scale, Option<SKPath> clip = default)
        => Rendered(format, scale, (info, cache, resources) => Rasterized(info, canvas => {
            canvas.Scale(scale);
            clip.Iter(path => canvas.ClipPath(path, SKClipOperation.Intersect, antialias: true));
            return Composed(canvas, cache, resources);
        }), detached: false);

    public IO<SKPicture> Picture(SKImageInfo format, float scale)
        => Rendered(format, scale, (info, cache, resources) => {
            using SKPictureRecorder recorder = new();
            SKCanvas canvas = recorder.BeginRecording(info.Rect, useRTree: true);
            canvas.Scale(scale);
            return Composed(canvas, cache, resources).Map(_ => recorder.EndRecording());
        });

    public IO<Unit> Pdf(Stream stream, SKDocumentPdfMetadata metadata, float scale)
        => Rendered(s_document, scale, (_, cache, resources) => {
            float dpi = metadata.RasterDpi > 0f ? metadata.RasterDpi : SKDocument.DefaultRasterDpi;
            using SKDocument? document = SKDocument.CreatePdf(stream, metadata with { RasterDpi = dpi * scale });
            return Optional(document).ToFin(Fault.Of(SkiaReason.Refused, Size)).Bind(owned => {
                Fin<Unit> PaintPage()
                    => Optional(owned.BeginPage(Size.Width, Size.Height)).ToFin(Fault.Of(SkiaReason.Refused, Size))
                        .Bind(page => Composed(page, cache, resources, scale));

                return Try.lift(PaintPage).Run().BiMap(
                    Succ: _ => {
                        owned.EndPage();
                        owned.Close();
                        return unit;
                    },
                    Fail: error => {
                        owned.Abort();
                        return error;
                    });
            });
        });

    public IO<Unit> Svg(Stream stream, float scale)
        => Rendered(s_document, scale, (info, cache, resources) => {
            SKRect bounds = SKRect.Create(Size);
            using SKCanvas? created = SKSvgCanvas.Create(bounds, stream);
            return Optional(created).ToFin(Fault.Of(SkiaReason.Refused, bounds)).Bind(canvas =>
                VisiblePanes.FoldM(unit, (_, pane) => RequiresRaster(pane)
                    ? Rasterized(info, raster => {
                        raster.Scale(scale);
                        return Placed(raster, cache, resources, pane);
                    }).Map(flat => flat.Using(held => {
                        canvas.DrawImage(held, SKRect.Create(info.Width / scale, info.Height / scale), s_sampling);
                        return unit;
                    }))
                    : Placed(canvas, cache, resources, pane, scale)).As());
        });

    private IO<T> Rendered<T>(SKImageInfo format, float scale, Func<SKImageInfo, PaintCache, ResourceLease, Fin<T>> render, bool detached = true) {
        return IO.lift(Capture);

        Fin<T> Capture() {
            SKSizeI pixels = Pixels(Size, scale);
            if (pixels.IsEmpty)
                return Fault.Of(SkiaReason.Refused, (Size, scale));

            SKImageInfo info = Format(format, pixels);
            using PaintCache cache = new(new PaintDevice.Raster(), info, s_scaled, detached);
            using ResourceLease resources = new();
            return render(info, cache, resources);
        }
    }

    private static bool RequiresRaster(CompositionPane pane)
        => pane.Opacity < 1f || pane.Painting.Blends || !pane.Painting.Backed.IsEmpty
            || pane.Painting.Roots.Exists(root => root.Preorder.Exists(node =>
                node.Alpha < 1f || !node.Filters.IsEmpty || (node.View.Style.Role.IsSome && !node.Style.Shadows.IsEmpty)
                || node.View is View.Mark { Figure: Figure.Field } or View.Image { Rules.Scale.IsSome: true }
                || (node.View is View.Mark mark && mark.Figure.Art.Exists(static marker => marker.Icon is Icon.Art { Tinted: false })
                    && (mark.Figure is Figure.Points { Opacity.IsSome: true } || !pane.Painting.Tones.IsEmpty || node.View.Style.Series.IsSome
                        || (node.Style.Strokes.Head.Map(static stroke => stroke.Color) || node.Style.Solid)
                            .Bind(node.Style.Color).Exists(static color => color.Alpha is > 0f and < 1f)))
                || ((node.HasBackground || node.View is View.Mark) && node.Style.Fills.Exists(static fill =>
                    fill is Material.Drawn or Material.Noise or Material.Art or Material.Gradient { Shape: GradientShape.Sweep }))));

    // --- [DRAWING]

    private Seq<CompositionPane> VisiblePanes
        => Panes.Filter(static pane => pane.Opacity > 0f && pane.Clip.ForAll(static clip => clip is { Width: > 0f, Height: > 0f })).Strict();

    private static Fin<SKImage> Rasterized(SKImageInfo info, Func<SKCanvas, Fin<Unit>> paint) {
        using SKSurface? surface = SKSurface.Create(info, s_scaled);
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, info)).Bind(owned =>
            paint(owned.Canvas).Bind(_ => Optional(owned.Snapshot()).ToFin(Fault.Of(SkiaReason.Refused, info))));
    }

    private Fin<Unit> Composed(SKCanvas canvas, PaintCache cache, ResourceLease resources, float requestScale = 1f)
        => VisiblePanes.FoldM(unit, (_, pane) => Placed(canvas, cache, resources, pane, requestScale)).As();

    private Fin<Unit> Placed(SKCanvas canvas, PaintCache cache, ResourceLease resources, CompositionPane pane, float requestScale = 1f) {
        using CanvasScope placed = new(canvas);
        pane.Clip.Iter(clip => canvas.ClipRect(clip, antialias: true));
        canvas.Translate(pane.Frame.Location);
        return Painter.Painted(canvas, cache, resources, pane.Painting, Some((Behind, SKRect.Create(SKPoint.Empty - pane.Frame.Location, Size))),
            pane.Opacity, requestScale: requestScale);
    }

    private static SKRect Offset(SKRect frame, SKPoint origin) => SKRect.Create(frame.Location - origin, frame.Size);
}
