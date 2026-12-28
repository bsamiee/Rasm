using System.ComponentModel;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Views drawn without a window, as they stand at one moment")]
public sealed record ViewRenderer {
    private static readonly Key s_pane = new Key.Named(nameof(ViewRenderer));
    private static readonly SKSurfaceProperties s_scaled = new(SKSurfacePropsFlags.UseDeviceIndependentFonts, SKPixelGeometry.Unknown);
    private static readonly ConditionalWeakTable<SKColorSpace, SKColorSpace> s_encoded = [];
    private static readonly ConditionalWeakTable<SKColorSpace, SKColorSpace> s_linear = [];
    private static readonly SKSamplingOptions s_sampling = new(SKFilterMode.Linear);

    private readonly Mount _mount;
    private readonly Option<Key> _region;
    private readonly Presentation _shown;

    public SKRect Bounds { get; }
    public Seq<PresentedPane> Panes { get; }
    [Description("Picture that glass and blur sample")]
    public Option<SKImage> Behind { get; init; }
    [Description("Blends in linear light, on pixels of half floats")]
    public bool Linear { get; init; }

    public SKSize Size => Bounds.Size;

    internal ViewRenderer(Mount mount, Option<Key> region = default) {
        Option<SKRect> window = mount.Stage.Detached(region);
        SKRect bounds = region.Bind(key => mount.Stage.Regions.Find(held => held.Key == key)).Map(static held => held.Frame).IfNone(mount.Stage.Bounds);
        (_mount, _region, _shown, Bounds) = (mount, region, mount.Presenting(mount, Presentation.Empty, [], animates: false), bounds);
        Panes = _shown.Panes.Filter(pane => pane.Visible && mount.Stage.Detached(pane.Region) == window && pane.Clip.IntersectsWith(bounds)).Strict();
    }

    internal static Fin<ViewRenderer> Of(View view, SolvedTheme theme, SKSize offered, Tier tier) {
        LayoutPass pass = new([], [], theme.Host.Fonts, theme.Host.Format, tier, offered.Width) { Height = offered.Height };
        SKSize natural = float.IsFinite(offered.Width) && float.IsFinite(offered.Height) ? offered
            : Layouts.Preferred(pass, Layouts.Built(pass, Cascade.Root(theme, theme.Over(tier, None), tier), Seq(s_pane), view, None, Some(offered)), offered);
        SKRect bounds = SKRect.Create(float.IsFinite(offered.Width) ? offered.Width : natural.Width, float.IsFinite(offered.Height) ? offered.Height : natural.Height);
        return from sized in Fault.Unless(bounds is { Width: > 0f, Height: > 0f }, SkiaReason.Refused, offered)
               from shown in Mount.Over(new Stage(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) }, theme, theme.Host.Fonts)
                   .Show([new PaneContent(s_pane, new Place.Panel(), tier, view) { Width = Sizing.Fill, Entrance = Some<Entrance>(new Entrance.Cut()) }], NodaTime.Duration.Zero)
               select new ViewRenderer(shown.Next);
    }

    // --- [TRANSITIONS]

    [Description("What the views show after these events, and the work the events ask for")]
    public (ViewRenderer Next, IO<Unit> Work) Send(params Seq<InputEvent> events)
        => events.Fold((Next: this, Work: unitIO), static (held, input) => held.Next.Stepped(
            held.Next._mount.Received(held.Next._shown, input, None, held.Next._mount.Laid.LastTick), held.Work));

    [Description("What the views show at this time, for the frames of a moving view")]
    public (ViewRenderer Next, IO<Unit> Work) At(NodaTime.Duration time) => Stepped(_mount.Advance(time), unitIO);

    private (ViewRenderer Next, IO<Unit> Work) Stepped((Mount Next, Dispatch Dispatch) step, IO<Unit> before)
        => (new ViewRenderer(step.Next, _region) { Behind = Behind, Linear = Linear }, step.Dispatch.Effects.Fold(before, static (prior, next) => prior >> next));

    // --- [FORMATS]

    internal static SKSizeI Pixels(SKSize size, float scale)
        => size is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity }
            && scale is > 0f and < float.PositiveInfinity
            && size.Width * scale is < int.MaxValue and var width
            && size.Height * scale is < int.MaxValue and var height
            ? SKRectI.Ceiling(SKRect.Create(width, height), outwards: true).Size
            : SKSizeI.Empty;

    private SKImageInfo Format(SKImageInfo format, SKSizeI pixels) {
        Option<PresentedPane> extendedPane = Panes.Find(static pane => pane.Painting.Extended);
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
            : format.ColorType is SKColorType.Unknown ? format.WithColorType(SKColorType.Rgba8888).WithAlphaType(SKAlphaType.Premul) : format;
        return precise.WithColorSpace(targetSpace).WithSize(pixels);
    }

    // --- [OUTPUTS]

    public IO<SKImage> Image(SKImageInfo format = default, float scale = 1f, Option<SKPath> clip = default)
        => Rendered(format, scale, (info, cache, resources) => Rasterized(info, canvas => {
            canvas.Scale(scale);
            clip.Iter(path => canvas.ClipPath(path, SKClipOperation.Intersect, antialias: true));
            return Drawn(canvas, cache, resources);
        }), detached: false);

    public IO<SKPicture> Picture(SKImageInfo format = default, float scale = 1f)
        => Rendered(format, scale, (info, cache, resources) => {
            using SKPictureRecorder recorder = new();
            SKCanvas canvas = recorder.BeginRecording(info.Rect, useRTree: true);
            canvas.Scale(scale);
            return Drawn(canvas, cache, resources).Map(_ => recorder.EndRecording());
        });

    public IO<Unit> Pdf(Stream stream, SKDocumentPdfMetadata metadata, float scale = 1f)
        => Rendered(default, scale, (_, cache, resources) => {
            float dpi = metadata.RasterDpi > 0f ? metadata.RasterDpi : SKDocument.DefaultRasterDpi;
            using SKDocument? document = SKDocument.CreatePdf(stream, metadata with { RasterDpi = dpi * scale });
            return Optional(document).ToFin(Fault.Of(SkiaReason.Refused, Size)).Bind(owned => {
                Fin<Unit> PaintPage()
                    => Optional(owned.BeginPage(Size.Width, Size.Height)).ToFin(Fault.Of(SkiaReason.Refused, Size))
                        .Bind(page => Drawn(page, cache, resources, scale));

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

    public IO<Unit> Svg(Stream stream, float scale = 1f)
        => Rendered(default, scale, (info, cache, resources) => {
            SKRect bounds = SKRect.Create(Size);
            using SKCanvas? created = SKSvgCanvas.Create(bounds, stream);
            return Optional(created).ToFin(Fault.Of(SkiaReason.Refused, bounds)).Bind(canvas =>
                Panes.FoldM(unit, (_, pane) => RequiresRaster(pane)
                    ? Rasterized(info, raster => {
                        raster.Scale(scale);
                        return PaneRenderer.Painted(raster, cache, resources, Seq(pane), Bounds, Behind);
                    }).Map(flat => flat.Using(held => {
                        canvas.DrawImage(held, SKRect.Create(info.Width / scale, info.Height / scale), s_sampling);
                        return unit;
                    }))
                    : PaneRenderer.Painted(canvas, cache, resources, Seq(pane), Bounds, Behind, scale)).As());
        });

    [Description("Draws with the top left corner at the origin of the canvas, which may belong to a window, a picture or a document")]
    public IO<Unit> Draw(SKCanvas canvas, SKImageInfo format = default) => Rendered(format, 1f, (_, cache, resources) => Drawn(canvas, cache, resources));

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

    private static bool RequiresRaster(PresentedPane pane)
        => pane.Opacity < 1f || pane.Painting.Blends || !pane.Painting.Backed.IsEmpty
            || pane.Painting.Roots.Exists(root => root.Preorder.Exists(node =>
                node.Alpha < 1f || !node.Filters.IsEmpty || (node.View.Style.Role.IsSome && !node.Style.Shadows.IsEmpty)
                || node.View is View.Mark { Figure: Figure.Field } or View.Image { Rules.Scale.IsSome: true }
                || (node.View is View.Mark mark && mark.Figure.Art.Exists(static marker => marker.Icon is Icon.Art { Tinted: false })
                    && (mark.Figure is Figure.Points { Opacity.IsSome: true } || !pane.Painting.Tones.IsEmpty || node.View.Style.Series.IsSome
                        || (node.Style.Strokes.Head.Map(static stroke => stroke.Color) || node.Style.Solid)
                            .Bind(node.Style.Color).Exists(static color => color.Alpha is > 0f and < 1f)))
                || ((node.HasBackground || node.View is View.Mark) && node.Style.Fills.Exists(static fill =>
                    fill is Paint.Effect or Paint.Noise or Paint.Art or Paint.Gradient { Shape: GradientShape.Sweep }))));

    // --- [DRAWING]

    private static Fin<SKImage> Rasterized(SKImageInfo info, Func<SKCanvas, Fin<Unit>> paint) {
        using SKSurface? surface = SKSurface.Create(info, s_scaled);
        return Optional(surface).ToFin(Fault.Of(SkiaReason.Refused, info)).Bind(owned =>
            paint(owned.Canvas).Bind(_ => Optional(owned.Snapshot()).ToFin(Fault.Of(SkiaReason.Refused, info))));
    }

    private Fin<Unit> Drawn(SKCanvas canvas, PaintCache cache, ResourceLease resources, float requestScale = 1f)
        => PaneRenderer.Painted(canvas, cache, resources, Panes, Bounds, Behind, requestScale);
}
