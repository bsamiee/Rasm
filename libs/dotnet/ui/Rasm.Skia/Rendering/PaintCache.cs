using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;
using Topten.RichTextKit;
using Wacton.Unicolour;

namespace Rasm.Skia.Rendering;

internal sealed record SubtreePictureKey(LayoutNode Root, float Headroom, SKMatrix Device);

internal sealed class PaintCache : IDisposable {

    // --- [STATE]

    private const long BytesPerMebibyte = 1024L * 1024L;
    private static readonly SKImageFilter s_source = SKImageFilter.CreateOffset(0f, 0f);
    private static readonly SKSamplingOptions s_mitchell = new(SKCubicResampler.Mitchell);

    private readonly SKImageInfo _target;
    private readonly SKSurfaceProperties _properties;
    private readonly ConditionalWeakTable<Shaping, Decoding> _media = [];
    private readonly Lock _decodeGate = new();
    private readonly System.Collections.Generic.HashSet<DecodedKey> _inflight = [];
    private readonly CancellationTokenSource _shutdown = new();
    private readonly CancellationToken _stopping;
    private bool _disposed;
    private readonly Seq<IDisposable> _slots;
    private Option<SceneAssets> _retained;

    internal PaintCache(PaintDevice device, SKImageInfo target, SKSurfaceProperties properties) {
        (Device, _target, _properties, _stopping) = (device, target, properties, _shutdown.Token);
        Space = target.ColorSpace ?? SkiaColors.Srgb;
        Boundary = ColorBoundary.Of(Space, target.ColorType, 1f);
        _slots = [TextOutlines, Outlines, Interiors, Contours, Levels, Arts, Decoded, SubtreePictures, Sprites, Labels, Slopes, Pictures, Uploads, Downsamples,
            Filters, Brushes, Valued, Dots, Stamps, Fields, Glyphs, ArtFrames, Shadows, Casts, Strokes, Fades, LayerPaints, Tints, Solids,
            Drafts, TextBlobs, GlyphPaints, TextRules, BackdropFilters, GlassRims];
    }

    internal PaintDevice Device { get; }
    internal SKColorSpace Space { get; }
    internal ColorBoundary Boundary { get; private set; }
    internal SKCanvasSaveLayerRecFlags Precision => _target.BytesPerPixel < 8 && Boundary.NeedsExtendedLayer ? SKCanvasSaveLayerRecFlags.F16ColorType : SKCanvasSaveLayerRecFlags.None;

    internal void ConfigureHeadroom(float headroom) {
        float clamped = headroom is > 1f and < float.PositiveInfinity ? headroom : 1f;
        if (Boundary.Headroom.CompareTo(clamped) is not 0)
            Boundary = ColorBoundary.Of(Space, _target.ColorType, clamped);
    }

    internal Option<SKTextBlob> Blob(ResourceLease resources, Typeset.Run run) => TextBlobs.GetOrAdd(resources, run, () => Optional(Positioned(run)));

    private SKTextBlob? Positioned(Typeset.Run run) {
        using SKFont font = TextRuns.FontAt(run.Typeface, run.FontSize, _properties);
        return SKTextBlob.CreatePositioned(MemoryMarshal.AsBytes(run.Glyphs.Span), SKTextEncoding.GlyphId, font, run.Positions.Span);
    }

    // --- [SCALE_INDEPENDENT_SLOTS]

    internal ResourceCache<Typeset, SKPath> TextOutlines { get; } = new(Release, capacity: 256, maxIdleMs: 30_000L);
    internal ResourceCache<OutlineKey, Outline> Outlines { get; } = new(Release, capacity: 1024, maxIdleMs: 30_000L);
    internal ResourceCache<MarkKey, Outline.Traced> Interiors { get; } = new(Release, capacity: 256, maxIdleMs: 30_000L);
    internal ResourceCache<MarkKey, Outline.Traced> Contours { get; } = new(Release, capacity: 256, maxIdleMs: 30_000L);
    internal ResourceCache<MarkKey, Seq<(int Step, Outline.Traced Cells)>> Levels { get; } = new(
        static value => value.Iter(static level => level.Cells.Dispose()),
        capacity: 128, maxIdleMs: 30_000L);
    private ResourceCache<(Shaping Shaping, ArtKey Key), LoadedArtwork> Arts { get; } = new(Release, capacity: 256, maxIdleMs: 60_000L);
    private ResourceCache<DecodedKey, Decoded> Decoded { get; } = new(Release, capacity: 128, maxBytes: 128L * BytesPerMebibyte, maxIdleMs: 60_000L);
    internal ResourceCache<SubtreePictureKey, SKPicture> SubtreePictures { get; } = new(Release, capacity: 128, maxBytes: 48L * BytesPerMebibyte, maxIdleMs: 30_000L);

    // --- [DEVICE_SPECIFIC_SLOTS]

    private ResourceCache<Typeset.Run, Option<SKTextBlob>> TextBlobs { get; } = new(Release, capacity: 1024, maxIdleMs: 15_000L);
    internal ResourceCache<(LayoutNode Layout, Option<Marker> Marker, float Diameter, float Scale, double Sample), Option<SKImage>> Sprites { get; } = new(Release, capacity: 256, maxIdleMs: 20_000L);
    internal ResourceCache<(Typeset Set, MarkKey Mark, float Offset), Option<SKTextBlob>> Labels { get; } = new(Release, capacity: 256, maxIdleMs: 20_000L);
    internal ResourceCache<(Outline Shape, float Scale), Option<Material.Image>> Slopes { get; } = new(
        static value => value.Iter(static map => map.Source.Dispose()),
        capacity: 64, maxIdleMs: 20_000L);
    private ResourceCache<ImageSource.Backed, SKImage> Pictures { get; } = new(Release, capacity: 64, maxBytes: 128L * BytesPerMebibyte, maxIdleMs: 20_000L);
    private ResourceCache<(ImageSource Source, uint ImageId), Option<SKImage>> Uploads { get; } = new(Release, capacity: 128, maxBytes: 128L * BytesPerMebibyte,
        maxIdleMs: 15_000L, weight: static held => held.Map(static img => img.Info.BytesSize64 * 4L / 3L).IfNone(64L));
    private ResourceCache<(ImageSource Source, uint ImageId, SKSizeI Pixels), Option<SKImage>> Downsamples { get; } = new(Release, capacity: 128, maxBytes: 64L * BytesPerMebibyte,
        maxIdleMs: 15_000L, weight: static held => held.Map(static img => img.Info.BytesSize64).IfNone(64L));
    internal ResourceCache<FillKey, Option<SKImageFilter>> Filters { get; } = new(Release, capacity: 256);
    internal ResourceCache<FillKey, Option<SKPaint>> Brushes { get; } = new(Release);
    internal ResourceCache<(LayoutNode Layout, SKImage Source, SKRect Crop, SKRect Target, SKSamplingOptions Sampling), Option<SKPaint>> Valued { get; } = new(Release, capacity: 128);
    internal ResourceCache<(MarkKey Mark, Seq<SKPaint> Paints), SKPicture> Dots { get; } = new(Release, capacity: 128, maxIdleMs: 15_000L);
    internal ResourceCache<(LayoutNode Layout, MarkKey Mark, Option<Marker> Marker, SKColorF Color, double Sample), Option<SKPicture>> Stamps { get; } = new(Release, capacity: 128, maxIdleMs: 15_000L);
    internal ResourceCache<(LayoutNode Layout, MarkKey Mark, Option<SKColorF> Lead), Option<SKPicture>> Fields { get; } = new(Release, capacity: 128, maxIdleMs: 15_000L);
    private ResourceCache<(OutlineKey Key, SKColorF Color), SKPicture> Glyphs { get; } = new(Release, maxIdleMs: 15_000L);
    private ResourceCache<(LoadedArtwork Artwork, double Sample), Option<SKPicture>> ArtFrames { get; } = new(Release, capacity: 64, maxIdleMs: 5_000L);
    private ResourceCache<(Shadow Shadow, SKColorF Color), SKPaint> Shadows { get; } = new(Release, capacity: 256);
    private ResourceCache<Seq<(Shadow Shadow, SKColorF Color)>, SKPaint> Casts { get; } = new(Release, capacity: 128);
    private ResourceCache<(SKStrokeCap Cap, SKStrokeJoin Join, Seq<PathEffect> Pattern, SKColorF Color, float Width, float Clock, Option<SKBlender> Blend), SKPaint> Strokes { get; } = new(Release);
    private ResourceCache<(SKPoint From, SKPoint To, float Start, float End), SKPaint> Fades { get; } = new(Release, capacity: 128);
    private ResourceCache<(float Alpha, Option<SKImageFilter> Filter, Option<SKBlender> Blend), SKPaint> LayerPaints { get; } = new(Release, capacity: 256);
    private ResourceCache<SKColorF, SKPaint> Tints { get; } = new(Release, capacity: 256);
    private ResourceCache<(SKColorF Color, Option<SKBlender> Blend), SKPaint> Solids { get; } = new(Release);
    private ResourceCache<(LayoutNode.Text Layout, TextSelection Selection), (Typeset Set, Inking Ink)> Drafts { get; } = new(capacity: 64);
    private ResourceCache<(SKColorF Color, float Width, float Blur, float Dash), SKPaint> GlyphPaints { get; } = new(Release);
    internal ResourceCache<(Typeset Set, int Run, UnderlineStyle Underline, StrikeThroughStyle Strike),
        Seq<(float Position, float Weight, bool Dashed, bool Underline, Seq<(float Start, float End)> Segments)>> TextRules { get; } = new();
    internal ResourceCache<(FillKey Fill, Backdrop Backdrop, Option<Material.Image> Map), Option<SKImageFilter>> BackdropFilters { get; } = new(Release, capacity: 128);
    internal ResourceCache<(GlassStyle Style, bool Dark, Material.Image Map, SKRect Frame), Option<SKPaint>> GlassRims { get; } = new(Release, capacity: 128);

    private static void Release(IDisposable held) => held.Dispose();

    private static void Release<T>(Option<T> held) where T : IDisposable => held.Iter(static value => value.Dispose());

    // --- [LAYERS]

    internal void Group(ResourceLease resources, SKCanvas canvas, SKRect hint, float alpha = 1f, Option<SKImageFilter> filter = default, Option<SKBlender> blend = default,
        bool isolate = false) {
        Option<SKPaint> paint = alpha < 1f || filter.IsSome || blend.IsSome
            ? Some(LayerPaints.GetOrAdd(resources, (alpha, filter, blend), () => SkiaColors.Tagged(
                new SKPaint { ImageFilter = filter.ValueUnsafe(), Blender = blend.ValueUnsafe() }, new SKColorF(0f, 0f, 0f, alpha))))
            : None;
        if (isolate || paint.IsSome)
            Layering.Enter(canvas, hint, paint.ValueUnsafe(), Precision);
    }

    internal Option<SKPaint> Cast(ResourceLease resources, Seq<(Shadow Shadow, SKColorF Color)> stack)
        => Some(stack).Filter(static held => !held.IsEmpty).Map(_ => Casts.GetOrAdd(resources, stack, () => {
            (Seq<(Shadow Shadow, SKColorF Color)> inside, Seq<(Shadow Shadow, SKColorF Color)> outside) = stack.Partition(static held => held.Shadow.Inside);
            Seq<SKImageFilter> graph = outside.Map(held => held.Shadow.Filtered(held.Color)).Strict().Add(s_source)
                + inside.Map(held => held.Shadow.Filtered(held.Color)).Strict();
            try {
                using SKImageFilter merged = SKImageFilter.CreateMerge([.. graph]);
                return new SKPaint { ImageFilter = merged };
            } finally {
                graph.Filter(static filter => !ReferenceEquals(filter, s_source)).Iter(static filter => filter.Dispose());
            }
        }));

    internal SKPaint Shadowed(ResourceLease resources, (Shadow Shadow, SKColorF Color) held)
        => Shadows.GetOrAdd(resources, held, () => {
            using SKMaskFilter? blur = held.Shadow.Blur > 0f ? SKMaskFilter.CreateBlur(SKBlurStyle.Normal, held.Shadow.Blur) : null;
            return SkiaColors.Tagged(new SKPaint { IsAntialias = true, MaskFilter = blur }, held.Color);
        });

    // --- [PAINTS]

    internal SKPaint Stroke(ResourceLease resources, Stroke stroke, SKColorF color, float width, uint ordinal, float clock, Option<SKBlender> blend) {
        Seq<PathEffect> pattern = stroke.Pattern(ordinal);
        float at = pattern.Exists(static effect => effect.Timed) ? clock : 0f;
        return Strokes.GetOrAdd(resources, (stroke.Cap, stroke.Join, pattern, color, width, at, blend), () => {
            using SKPathEffect? effect = PathEffect.Compose(pattern, width, at).ValueUnsafe();
            return SkiaColors.Tagged(new SKPaint {
                IsAntialias = true, Style = SKPaintStyle.Stroke, StrokeWidth = width,
                StrokeCap = stroke.Cap, StrokeJoin = stroke.Join, PathEffect = effect, Blender = blend.ValueUnsafe(),
            }, color);
        });
    }

    internal SKPaint FadeMask(ResourceLease resources, (SKPoint From, SKPoint To, float Start, float End) fade)
        => Fades.GetOrAdd(resources, fade, () => SKShader.CreateLinearGradient(fade.From, fade.To, [SKColors.Transparent, SKColors.Black, SKColors.Black, SKColors.Transparent],
            [0f, fade.Start, 1f - fade.End, 1f], SKShaderTileMode.Clamp).Using(static shader => new SKPaint { Shader = shader, BlendMode = SKBlendMode.DstIn }));

    internal Option<SKPaint> Tint(ResourceLease resources, Icon.Art source, Func<Option<SKColorF>> color)
        => source.Tinted
            ? color().Map(tint => Tints.GetOrAdd(resources, tint, () => tint.Tinting().Using(static filter => new SKPaint { ColorFilter = filter })))
            : None;

    internal SKPaint Solid(ResourceLease resources, SKColorF color, Option<SKBlender> blend)
        => Solids.GetOrAdd(resources, (color, blend), () => SkiaColors.Tagged(new SKPaint { IsAntialias = true, Blender = blend.ValueUnsafe() }, color));

    internal (Typeset Set, Inking Ink) Draft(ResourceLease resources, LayoutNode.Text layout, TextSelection selection, Shaping shaping)
        => Drafts.GetOrAdd(resources, (layout, selection), () => {
            (Passage passage, Inking ink) = Typesetting.Composed(shaping, layout.Inner, layout.Written with { Spans = [selection.Text] },
                Some(selection), layout.Cascade.Theme.Host.Format.Culture);
            Typeset set = layout.Typeset.Paragraph.Passage == passage ? layout.Typeset : new Paragraph(passage).At(layout.Typeset.Width);
            return (set, ink);
        });

    internal SKPaint GlyphPaint(ResourceLease resources, SKColorF color, float width = 0f, float sigma = 0f, float dashLength = 0f)
        => GlyphPaints.GetOrAdd(resources, (color, width, sigma, dashLength), () => {
            using SKMaskFilter? blur = sigma > 0f ? SKMaskFilter.CreateBlur(SKBlurStyle.Normal, sigma) : null;
            using SKPathEffect? dash = dashLength > 0f ? SKPathEffect.CreateDash([dashLength, dashLength], dashLength) : null;
            return SkiaColors.Tagged(new SKPaint {
                IsAntialias = true,
                Style = width > 0f ? SKPaintStyle.Stroke : SKPaintStyle.Fill,
                StrokeWidth = width, StrokeCap = SKStrokeCap.Square, StrokeJoin = SKStrokeJoin.Round, MaskFilter = blur, PathEffect = dash,
            }, color);
        });

    internal Option<SKPicture> Glyph(ResourceLease resources, OutlineKey key, SKColorF color)
        => Outline.Keyed(Outlines, resources, key).ToOption().Map(outline => Glyphs.GetOrAdd(resources, (key, color), () => Recorded(key.Frame, canvas => outline.Draw(canvas, Solid(resources, color, None)))));

    // --- [IMAGES]

    internal (SKImage Image, SKRect SourceRect, SKSamplingOptions Sampling) PrepareImage(ResourceLease resources, ImageSource origin, SKImage source, SKRect crop, SKRect target,
        SKMatrix device, ImageRendering rendering, bool resample) {
        SKMatrix map = device.PreConcat(ImageFit.Mapping(crop, target));
        (float density, SKSize axes) = SamplingScale(map, crop);
        Option<(SKImage Image, SKRect SourceRect, SKSamplingOptions Sampling)> preferred = Device switch {
            PaintDevice.Raster when resample && crop == SKRect.Create(source.Width, source.Height) && rendering.WantsDownsample(density)
                => RasterTier(resources, origin, source, axes),
            PaintDevice.Raster => None,
            PaintDevice.Ganesh or PaintDevice.Graphite when rendering.PrefersMipmaps(density) => Mipmapped(resources, origin, source)
                .Map(image => (image, crop, rendering.Sampling(density, hasMipmaps: true))),
            PaintDevice.Ganesh or PaintDevice.Graphite => None,
        };
        return preferred.IfNone((source, crop, rendering.Sampling(density)));
    }

    private Option<SKImage> Mipmapped(ResourceLease resources, ImageSource origin, SKImage source)
        => Uploads.GetOrAdd(resources, (origin, source.UniqueId), () => Optional(Device switch {
            PaintDevice.Graphite { Recorder: var recorder } => source.ToTextureImage(recorder, mipmapped: true),
            PaintDevice.Ganesh { Context: GRContext context } => source.ToTextureImage(context, mipmapped: true, budgeted: true),
            PaintDevice.Ganesh or PaintDevice.Raster => null,
        }).Filter(upload => !ReferenceEquals(upload, source))) || Optional(source).Filter(static held => held.IsTextureBacked);

    private Option<(SKImage Image, SKRect SourceRect, SKSamplingOptions Sampling)> RasterTier(ResourceLease resources, ImageSource origin, SKImage source, SKSize axes) {
        SKSizeI pixels = new(Tier(source.Width, axes.Width), Tier(source.Height, axes.Height));
        return source.Info.Size == pixels
            ? None
            : Downsamples.GetOrAdd(resources, (origin, source.UniqueId, pixels), () => Downsampled(source, pixels))
                .Map(image => (image, SKRect.Create(image.Width, image.Height), new SKSamplingOptions(SKFilterMode.Linear)));
    }

    private static int Tier(int width, float density)
        => density switch {
            > 0f and < 0.5f => int.Max(1, (int)float.Ceiling(float.ScaleB(width, 1 + float.ILogB(density)))),
            _ => width,
        };

    private static (float Minimum, SKSize Axes) SamplingScale(SKMatrix map, SKRect rect)
        => map switch {
            { Persp0: 0f, Persp1: 0f, Persp2: 1f } => ScaleOf(new SKPoint(map.ScaleX, map.SkewY), new SKPoint(map.SkewX, map.ScaleY)),
            _ => Seq(rect.Location, new SKPoint(rect.Right, rect.Top), new SKPoint(rect.Left, rect.Bottom), new SKPoint(rect.Right, rect.Bottom),
                    new SKPoint(rect.MidX, rect.MidY)).Map(at => {
                        SKPoint center = map.MapPoint(at);
                        return ScaleOf(map.MapPoint(at.X + 1f, at.Y) - center, map.MapPoint(at.X, at.Y + 1f) - center);
                    }).Fold((1f, new SKSize(0f, 0f)), static (extent, sample) =>
                        (float.Min(extent.Item1, sample.Minimum), new SKSize(float.Max(extent.Item2.Width, sample.Axes.Width),
                            float.Max(extent.Item2.Height, sample.Axes.Height)))),
        };

    private static (float Minimum, SKSize Axes) ScaleOf(SKPoint x, SKPoint y) {
        float sum = float.Hypot(x.X + y.Y, x.Y - y.X);
        float difference = float.Hypot(x.X - y.Y, x.Y + y.X);
        float largest = (sum + difference) * 0.5f;
        float determinant = float.Abs(x.X * y.Y - x.Y * y.X);
        return largest is > 0f and < float.PositiveInfinity
            ? (determinant / largest, new SKSize(x.Length, y.Length))
            : (1f, new SKSize(1f, 1f));
    }

    private static Option<SKImage> Downsampled(SKImage source, SKSizeI targetPixels) {
        using SKBitmap bitmap = new();
        return bitmap.TryAllocPixels(source.Info.WithSize(targetPixels)) ? Scaled(source, bitmap) : None;
    }

    private static Option<SKImage> Scaled(SKImage source, SKBitmap bitmap) {
        using SKPixmap? pixmap = bitmap.PeekPixels();
        return Optional(pixmap).Filter(held => source.ScalePixels(held, s_mitchell)).Bind(_ => {
            bitmap.SetImmutable();
            return Optional(SKImage.FromBitmap(bitmap));
        });
    }

    // --- [OFFSCREENS]

    internal static SKPicture Recorded(SKRect cull, Action<SKCanvas> draw, bool useRTree = false) {
        using SKPictureRecorder recorder = new();
        draw(recorder.BeginRecording(cull, useRTree));
        return recorder.EndRecording();
    }

    internal Option<SKImage> Rasterized(SKSize size, float scale, SKColorType type, Action<SKCanvas> draw) {
        SKSizeI pixels = Composition.Pixels(size, scale);
        using SKSurface? surface = Offscreen(new SKImageInfo(int.Max(1, pixels.Width), int.Max(1, pixels.Height), type, SKAlphaType.Premul, Space));
        return Optional(surface).Map(held => {
            held.Canvas.Scale(scale);
            draw(held.Canvas);
            return held.Snapshot();
        });
    }

    private SKSurface? Offscreen(SKImageInfo info)
        => Device switch {
            PaintDevice.Raster => SKSurface.Create(info, _properties),
            PaintDevice.Ganesh { Context: var context } => SKSurface.Create(context, budgeted: true, info, _properties),
            PaintDevice.Graphite { Recorder: var recorder } => SKSurface.Create(recorder, info, _properties),
        };

    // --- [RETENTION]

    internal async Task PrefetchAsync(Painting painting, float scale, Action? invalidate, CancellationToken cancellation) {
        using ResourceLease lease = painting.Retain();
        using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(cancellation, _stopping);
        await Parallel.ForEachAsync(
            painting.Roots.Bind(static root => root.Preorder)
                .Choose(layout => layout.View is View.Image { Source: ImageSource.Encoded { Animated: false } encoded } image
                    ? Some(Decoding.Requested(layout, image, encoded, scale))
                    : None).Distinct(),
            linked.Token,
            (key, stopping) => PrefetchOneAsync(key, invalidate, stopping)).ConfigureAwait(false);
    }

    private async ValueTask PrefetchOneAsync(DecodedKey key, Action? invalidate, CancellationToken cancellation) {
        bool started;
        lock (_decodeGate)
            started = !_disposed && !cancellation.IsCancellationRequested && !Decoded.Contains(key) && _inflight.Add(key);

        if (!started)
            return;

        try {
            Fin<Decoded> result = await Decoding.DecodeCpuAsync(key, cancellation).ConfigureAwait(false);
            result.Iter(decoded => {
                bool published;
                lock (_decodeGate) {
                    published = !_disposed && !cancellation.IsCancellationRequested && !Decoded.Contains(key);
                    if (published)
                        Decoded.Store(key, decoded);
                }

                if (published)
                    invalidate?.Invoke();
                else
                    decoded.Dispose();
            });
        } finally {
            lock (_decodeGate)
                _inflight.Remove(key);
        }
    }

    internal Fin<PaintAssets> Retain(ResourceLease resources, Painting painting, float scale) {
        ConfigureHeadroom(painting.Root.Cascade.Theme.Host.Headroom);
        TrimPictures();
        Seq<LayoutNode> roots = painting.Roots;
        SceneAssets scene = _retained.Filter(held => held.Roots == roots).IfNone(() => Scene(painting, roots));
        _retained = Some(scene);
        Decoding media = _media.GetValue(painting.Shaping, shaping => new Decoding(_target, shaping, info => Optional(Offscreen(info))));
        HashMap<LayoutNode, DecodedKey> requests = toHashMap(scene.Images.Choose(held =>
            from encoded in Optional(held.Image.Source as ImageSource.Encoded)
            select (held.Layout, Decoding.Requested(held.Layout, held.Image, encoded, scale))));
        return (scene.Art.Values.ToSeq().Distinct().Traverse(key => Arts.GetOrAdd(resources, (painting.Shaping, key), () => media.Load(key)).Map(art => (key, art))).As(),
                requests.Values.ToSeq().Distinct().Traverse(key => DecodedFor(resources, key, media).Map(frames => (key, frames))).As(),
                scene.Images.Choose(static held => Optional(held.Image.Source as ImageSource.Backed)).Distinct()
                    .Traverse(source => Pictures.GetOrAdd(resources, source, static backed => backed.Retain().ToFin(Fault.Of(SkiaReason.Unreadable, backed.Info)),
                        lease => lease.Open(Device)).Map(image => (source, image))).As(),
                PinStillImages(resources, scene.Images))
            .Apply((arts, decoded, opened, _) => {
                HashMap<ArtKey, LoadedArtwork> loaded = toHashMap(arts);
                HashMap<DecodedKey, Decoded> frames = toHashMap(decoded);
                return new PaintAssets(
                    toHashMap(scene.Art.AsIterable().ToSeq().Choose(pair => loaded.Find(pair.Value).Map(art => (pair.Key, art)))),
                    toHashMap(requests.AsIterable().ToSeq().Choose(pair => frames.Find(pair.Value).Map(image => (pair.Key, image)))),
                    toHashMap(opened), scene.Series);
            }).As();
    }

    private Fin<Decoded> DecodedFor(ResourceLease resources, DecodedKey key, Decoding media) {
        lock (_decodeGate)
            return Decoded.GetOrAdd(resources, key, () => media.Decode(key));
    }

    private static Fin<Unit> PinStillImages(ResourceLease resources, Seq<(LayoutNode Layout, View.Image Image)> images)
        => images.Choose(static held => Optional(held.Image.Source as ImageSource.Still)).Distinct().FoldM(unit, (_, still) => still.Retain()
            .ToFin(Fault.Of(SkiaReason.Unreadable, still.Info)).Map(held => fun(() => resources.Pin(held))())).As();

    private static SceneAssets Scene(Painting painting, Seq<LayoutNode> roots) {
        Seq<LayoutNode> drawn = roots.Bind(static root => root.Preorder).Strict();
        return new(roots,
            toHashMap(from layout in drawn
                      from art in layout.Artwork.Distinct()
                      select ((layout, art), Keyed(layout, art))),
            drawn.Choose(layout => layout.View.Case<View.Image>().Map(image => (layout, image))).Strict(),
            painting.Root.Cascade.Theme.Series((int)drawn.Choose(static layout => layout.View.Style.Series).Map(static held => held.Ordinal + 1u).Max(0u)));
    }

    private static ArtKey Keyed(LayoutNode layout, Icon.Art art) {
        bool shaded = art.Shaded(layout.Inner.Background);
        return Icon.Art.IsLottie(art.Shown(shaded))
            ? new ArtKey.Lottie(art, shaded)
            : new ArtKey.Vector(art, shaded,
                art.Tinted ? None : layout.Style.Color(layout.Style.Text).Map(static color => (SKColor)color),
                toHashMap(toSeq(art.Classes.AsIterable()).Choose(pair => layout.Style.Color(pair.Value).Map(color => (pair.Key, (SKColor)color)))),
                toHashMap(from row in Decoding.Keywords
                          from color in layout.Style.Color(row.Token).ToSeq()
                          from keyword in row.Keywords
                          select (keyword, (SKColor)color)));
    }

    internal void TrimPictures() {
        lock (_decodeGate)
            Decoded.Trim();

        Pictures.Trim();
        Uploads.Trim();
        Downsamples.Trim();
        SubtreePictures.Trim();
    }

    internal Option<SKPicture> ArtFrame(ResourceLease resources, LoadedArtwork art, NodaTime.Duration now)
        => art.Sample(now).Match(
            Some: frame => ArtFrames.GetOrAdd(resources, (art, frame), () => art.Frame(frame)),
            None: () => art.Frame(0d));

    internal void RequireLive() {
        lock (_decodeGate)
            ObjectDisposedException.ThrowIf(_disposed, this);
    }

    public void Dispose() {
        lock (_decodeGate) {
            if (_disposed)
                return;

            _disposed = true;
        }

        Seq<Action> release = [_shutdown.Cancel, _shutdown.Dispose, .. _slots.Map<Action>(static slot => slot.Dispose)];
        release.Traverse(static operation => Try.lift(operation).Run()).As().ThrowIfFail();
    }
}

internal sealed record SceneAssets(
    Seq<LayoutNode> Roots,
    HashMap<(LayoutNode Layout, Icon.Art Source), ArtKey> Art,
    Seq<(LayoutNode Layout, View.Image Image)> Images,
    Seq<Unicolour> Series);

internal sealed record PaintAssets(
    HashMap<(LayoutNode Layout, Icon.Art Source), LoadedArtwork> Art,
    HashMap<LayoutNode, Decoded> Encoded,
    HashMap<ImageSource.Backed, SKImage> Backed,
    Seq<Unicolour> Series) {
    internal Option<SKImage> Frame(LayoutNode layout, View.Image image, NodaTime.Duration now)
        => image.Source switch {
            ImageSource.Still { Image: var still } => Some(still),
            ImageSource.Backed backed => Backed.Find(backed),
            ImageSource.Encoded => Encoded.Find(layout).Map(frames => frames.At(now)),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Disposables {
    extension<T>(T resource) where T : IDisposable {
        internal TResult Using<TResult>(Func<T, TResult> use) {
            using (resource) return use(resource);
        }
    }
}
