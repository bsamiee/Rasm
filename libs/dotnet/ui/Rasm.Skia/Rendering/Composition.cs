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
    private static readonly SKImageInfo s_document = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, SkiaColors.Srgb);

    public Composition(SKSize size, params Seq<(Painting Painting, SKRect Frame, float Opacity)> panes)
        : this(size, panes.Map(static pane => new CompositionPane(pane.Painting, pane.Frame, pane.Opacity)).Strict()) { }

    private Composition(SKSize size, Seq<CompositionPane> layers) => (Size, Panes) = (size, layers);

    public SKSize Size { get; init; }
    public Seq<CompositionPane> Panes { get; init; }
    public Option<SKImage> Behind { get; init; }
    public bool Linear { get; init; }

    public static Composition Mounted(SKSize size, Seq<MountedPane> panes, SKPoint origin = default)
        => new(size, panes.Map(pane => new CompositionPane(pane.Painting, Offset(pane.Frame, origin), pane.Opacity) { Clip = Offset(pane.Clip, origin) }).Strict());

    internal static SKSizeI Pixels(SKSize size, float scale) => SKRectI.Ceiling(SKRect.Create(size.Width * scale, size.Height * scale), outwards: true).Size;

    private SKImageInfo Format(SKImageInfo format, float scale) {
        bool extended = Panes.Exists(static pane => pane.Painting.Extended);
        SKColorSpace sourceSpace = format.ColorSpace
            ?? Panes.Find(static pane => pane.Painting.Extended)
                .Map(static pane => SkiaColors.SpaceOf(pane.Painting.Gamut))
                .IfNone(s_document.ColorSpace);
        SKColorSpace targetSpace = Linear
            ? s_linear.GetOrAdd(sourceSpace, static space => space.GammaIsLinear ? space : space.ToLinearGamma())
            : s_encoded.GetOrAdd(sourceSpace, static space => space.GammaIsLinear ? space.ToSrgbGamma() : space);
        SKImageInfo precise = extended || Linear
            ? format.WithColorType(SKColorType.RgbaF16).WithAlphaType(SKAlphaType.Premul)
            : format.ColorType is SKColorType.Unknown ? format.WithColorType(s_document.ColorType).WithAlphaType(SKAlphaType.Premul) : format;
        return precise.WithColorSpace(targetSpace).WithSize(Pixels(Size, scale));
    }

    // --- [OUTPUTS]

    public IO<SKImage> Image(SKImageInfo format, float scale, Option<SKPath> clip = default) => IO.lift(() => Imaged(Format(format, scale), scale, clip));

    public IO<SKPicture> Picture(SKImageInfo format, float scale)
        => IO.lift(() => {
            SKImageInfo info = Format(format, scale);
            using SKPictureRecorder recorder = new();
            return Scaled(recorder.BeginRecording(info.Rect, useRTree: true), scale, info).Map(_ => recorder.EndRecording());
        });

    public IO<Unit> Pdf(Stream stream, SKDocumentPdfMetadata metadata, float scale)
        => IO.lift(() => {
            float dpi = metadata.RasterDpi > 0f ? metadata.RasterDpi : SKDocument.DefaultRasterDpi;
            using SKDocument? document = SKDocument.CreatePdf(stream, metadata with { RasterDpi = dpi * scale });
            return Optional(document).ToFin(Fault.Of(SkiaReason.Refused, Size)).Bind(owned => {
                Fin<Unit> PaintPage()
                    => Optional(owned.BeginPage(Size.Width, Size.Height)).ToFin(Fault.Of(SkiaReason.Refused, Size))
                        .Bind(page => Composed(Format(s_document, scale), (cache, resources, pane) => Placed(page, cache, resources, pane)));

                Fin<Unit> painted = Try.lift(PaintPage).Run();
                return painted.BiMap(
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
        => IO.lift(() => {
            SKRect bounds = SKRect.Create(Size);
            using SKCanvas canvas = SKSvgCanvas.Create(bounds, stream);
            SKImageInfo info = Format(s_document, scale);
            return Composed(info, (cache, resources, pane) => pane.Opacity < 1f || pane.Painting.Blends || !pane.Painting.Backed.IsEmpty
                || pane.Painting.Roots.Exists(static root => root.Preorder.Exists(static node =>
                    node.Alpha < 1f || (node.View.Style.Role.IsSome && !node.Style.Filters.IsEmpty)
                    || node.View is View.Mark { Figure: Figure.Field } or View.Image { Rules.Scale.IsSome: true }
                    || ((node.HasBackground || node.View is View.Mark) && node.Style.Fills.Exists(static fill =>
                        fill is Material.Drawn or Material.Noise or Material.Art or Material.Gradient { Shape: GradientShape.Sweep }))))
                ? (this with { Panes = [pane] }).Imaged(info, scale).Map(flat => flat.Using(held => fun(() => canvas.DrawImage(held, bounds, s_sampling))()))
                : Placed(canvas, cache, resources, pane));
        });

    // --- [DRAWING]

    private Fin<SKImage> Imaged(SKImageInfo info, float scale, Option<SKPath> clip = default) {
        using SKSurface? surface = SKSurface.Create(info, s_scaled);
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, info)).Bind(owned => Scaled(owned.Canvas, scale, info, clip).Map(_ => owned.Snapshot()));
    }

    private Fin<Unit> Scaled(SKCanvas canvas, float scale, SKImageInfo info, Option<SKPath> clip = default) {
        canvas.Scale(scale);
        clip.Iter(path => canvas.ClipPath(path, SKClipOperation.Intersect, antialias: true));
        return Composed(info, (cache, resources, pane) => Placed(canvas, cache, resources, pane));
    }

    private Fin<Unit> Composed(SKImageInfo info, Func<PaintCache, ResourceLease, CompositionPane, Fin<Unit>> place) {
        using PaintCache cache = new(new PaintDevice.Raster(), info, s_scaled);
        using ResourceLease lease = new();
        return Panes.Filter(static pane => pane.Opacity > 0f && pane.Clip.ForAll(static clip => clip is { Width: > 0f, Height: > 0f }))
            .FoldM(unit, (_, pane) => place(cache, lease, pane)).As();
    }

    private Fin<Unit> Placed(SKCanvas canvas, PaintCache cache, ResourceLease resources, CompositionPane pane) {
        using SKAutoCanvasRestore placed = new(canvas);
        pane.Clip.Iter(clip => canvas.ClipRect(clip, antialias: true));
        canvas.Translate(pane.Frame.Location);
        cache.ConfigureHeadroom(pane.Painting.Root.Cascade.Theme.Host.Headroom);
        cache.Group(resources, canvas, pane.Painting.Bounds, pane.Opacity, isolate: pane.Painting.Blends);
        return Painter.Painted(canvas, cache, resources, pane.Painting, Some((Behind, SKRect.Create(SKPoint.Empty - pane.Frame.Location, Size))));
    }

    private static SKRect Offset(SKRect frame, SKPoint origin) => SKRect.Create(frame.Location - origin, frame.Size);
}
