using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.Skia.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SubtreePictureKey(LayoutNode Root, float Headroom, SKMatrix Device);

internal sealed record SceneAssets(
    Seq<LayoutNode> Roots,
    HashMap<(LayoutNode Layout, Icon.Art Source), ArtKey> Art,
    Seq<(LayoutNode Layout, View.Image Image)> Images);

internal sealed record PaintAssets(
    HashMap<(LayoutNode Layout, Icon.Art Source), (ArtKey Key, LoadedArtwork Media)> Art,
    HashMap<LayoutNode, Decoded> Encoded,
    HashMap<ImageSource.Backed, SKImage> Backed) {
    internal Option<SKImage> Frame(ResourceLease resources, LayoutNode layout, View.Image image, NodaTime.Duration now)
        => image.Source switch {
            ImageSource.Still { Image: var still } => Some(still),
            ImageSource.Backed backed => Backed.Find(backed),
            ImageSource.Encoded => Encoded.Find(layout).Bind(frames => frames.At(resources, now)),
        };
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class PaintCache(PaintDevice device, SKImageInfo target, SKSurfaceProperties properties, bool detached, ResourcePool pool) : IDisposable {

    // --- [STATE]

    private const float Slack = 1f / 1024f;
    private static readonly SKImageFilter s_source = SKImageFilter.CreateOffset(0f, 0f);

    private readonly PaintDevice _device = device;
    private readonly ConditionalWeakTable<Shaping, Decoding> _media = [];
    private readonly CancellationTokenSource _shutdown = new();
    private readonly CancellationToken _stopping;
    private bool _disposed;
    private Option<SceneAssets> _retained;

    internal PaintCache(PaintDevice device, SKImageInfo target, SKSurfaceProperties properties, bool detached = false)
        : this(device, target, properties, detached, new ResourcePool()) => _stopping = _shutdown.Token;

    internal ColorBoundary Boundary { get; private set; } = ColorBoundary.Of(target.ColorSpace ?? SkiaColors.Srgb, target.ColorType, 1f);
    internal static SKPaint SourcePaint { get; } = new() { BlendMode = SKBlendMode.Src };

    internal bool Detached => detached;
    private SKCanvasSaveLayerRecFlags Precision => target.BytesPerPixel < 8 && Boundary.NeedsExtendedLayer ? SKCanvasSaveLayerRecFlags.F16ColorType : SKCanvasSaveLayerRecFlags.None;

    internal Option<SKTextBlob> Blob(ResourceLease resources, Typeset.Run run) => TextBlobs.GetOrAdd(resources, run, () => Optional(Positioned(run)));

    private SKTextBlob? Positioned(Typeset.Run run) {
        using SKFont font = TextRuns.FontAt(run.Typeface, run.FontSize, properties, embeddedBitmaps: run.HasColorBitmaps);
        return SKTextBlob.CreatePositioned(MemoryMarshal.AsBytes(run.Glyphs.Span), SKTextEncoding.GlyphId, font, run.Positions.Span);
    }

    // --- [SCALE_INDEPENDENT_SLOTS]

    internal ResourceCache<Typeset, SKPath> TextOutlines { get; } = new(Release, pool);
    internal ResourceCache<OutlineKey, Outline> Outlines { get; } = new(Release, pool);
    internal ResourceCache<MarkKey, Outline.Traced> Interiors { get; } = new(Release, pool);
    internal ResourceCache<MarkKey, Outline.Traced> Contours { get; } = new(Release, pool);
    internal ResourceCache<MarkKey, Seq<(int Step, Outline.Traced Cells)>> Levels { get; } = new(
        static value => Disposables.DisposeAll(value.Map<Action>(static level => level.Cells.Dispose)), pool);
    private ResourceCache<(Shaping Shaping, ArtKey Key), LoadedArtwork> Arts { get; } = new(Release, pool);
    private ResourceCache<DecodedKey, Decoded> Decoded { get; } = new(Release, pool);
    internal ResourceCache<SubtreePictureKey, SKPicture> SubtreePictures { get; } = new(Release, pool);

    // --- [DEVICE_SPECIFIC_SLOTS]

    private ResourceCache<Typeset.Run, Option<SKTextBlob>> TextBlobs { get; } = new(Release, pool);
    internal ResourceCache<(LayoutNode Layout, Option<Marker> Marker, float Diameter, float Density, double Sample), Option<SKImage>> Sprites { get; } = new(Release, pool);
    internal ResourceCache<(Typeset Set, MarkKey Mark, float Offset), Option<SKTextBlob>> Labels { get; } = new(Release, pool);
    internal ResourceCache<(OutlineKey Outline, float Density), Option<Material.Image>> Slopes { get; } = new(
        static value => value.Iter(static map => map.Source.Dispose()), pool);
    private ResourceCache<ImageSource.Backed, SKImage> Pictures { get; } = new(Release, pool);
    private ResourceCache<(uint ImageId, bool Mipmapped), Option<SKImage>> Uploads { get; } = new(Release, pool);
    private ResourceCache<(uint ImageId, SKRectI Subset), Option<SKImage>> Crops { get; } = new(Release, pool);
    internal ResourceCache<FillKey, Option<SKImageFilter>> Filters { get; } = new(Release, pool);
    internal ResourceCache<FillKey, Option<SKPaint>> Brushes { get; } = new(Release, pool);
    internal ResourceCache<(LayoutNode Layout, uint ImageId, SKRect Crop, SKRect Target, SKSamplingOptions Sampling, HashMap<StyleState, float> Tones, bool Extended),
        Option<SKPaint>> Valued { get; } = new(Release, pool);
    internal ResourceCache<(LayoutNode Layout, MarkKey Mark, HashMap<StyleState, float> Tones, float Clock), SKPicture> Dots { get; } = new(Release, pool);
    internal ResourceCache<(LayoutNode Layout, MarkKey Mark, Option<Marker> Marker, SKColorF Color, double Sample), Option<SKPicture>> Stamps { get; } = new(Release, pool);
    internal ResourceCache<(LayoutNode Layout, MarkKey Mark, Option<SKColorF> Lead, HashMap<StyleState, float> Tones, bool Extended), Option<SKPicture>> Fields { get; } = new(
        Release, pool);
    private ResourceCache<(OutlineKey Key, SKColorF Color), SKPicture> Glyphs { get; } = new(Release, pool);
    private ResourceCache<(Shaping Shaping, ArtKey Key, double Sample), Option<SKPicture>> ArtFrames { get; } = new(Release, pool);
    private ResourceCache<Seq<(Shadow Shadow, SKColorF Color)>, SKPaint> Casts { get; } = new(Release, pool);
    private ResourceCache<(SKStrokeCap Cap, SKStrokeJoin Join, float Miter, Seq<PathEffect> Pattern, SKColorF Color, float Width, float Clock, Option<SKBlender> Blend),
        SKPaint> Strokes { get; } = new(Release, pool);
    private ResourceCache<(SKPoint From, SKPoint To, float Start, float End), SKPaint> Fades { get; } = new(Release, pool);
    private ResourceCache<(float Alpha, Option<FillKey> Filter, Option<SKBlender> Blend), SKPaint> LayerPaints { get; } = new(Release, pool);
    private ResourceCache<SKColorF, SKPaint> Tints { get; } = new(Release, pool);
    private ResourceCache<(SKColorF Color, Option<SKBlender> Blend), SKPaint> Solids { get; } = new(Release, pool);
    private ResourceCache<(LayoutNode.Text Layout, TextSelection Selection), (Typeset Set, Inking Ink, Typeset CaretSet)> Drafts { get; } = new(release: null, pool);
    private ResourceCache<(SKColorF Color, float Width, float Blur, float Dash), SKPaint> GlyphPaints { get; } = new(Release, pool);
    internal ResourceCache<(Typeset Set, int Run, UnderlineStyle Underline, StrikeThroughStyle Strike),
        Seq<(float Position, float Weight, bool Dashed, bool Underline, Seq<(float Start, float End)> Segments)>> TextRules { get; } = new(release: null, pool);
    internal ResourceCache<(FillKey Fill, Backdrop Backdrop, Option<uint> SlopeId), Option<SKImageFilter>> BackdropFilters { get; } = new(Release, pool);
    internal ResourceCache<(GlassStyle Style, bool Dark, uint SlopeId, SKRect Frame), Option<SKPaint>> GlassRims { get; } = new(Release, pool);

    private static void Release(IDisposable held) => held.Dispose();

    private static void Release<T>(Option<T> held) where T : IDisposable => held.Iter(static value => value.Dispose());

    // --- [LAYERS]

    internal static bool Finite(SKRect rect)
        => float.IsFinite(rect.Left) && float.IsFinite(rect.Top) && float.IsFinite(rect.Right) && float.IsFinite(rect.Bottom);

    internal void Enter(SKCanvas canvas, SKRect hint, SKPaint? paint, bool filtered) {
        bool bounded = Finite(hint) && ImageRules.FinitePositive(hint.Size);
        if (Precision is SKCanvasSaveLayerRecFlags.None) {
            _ = bounded ? canvas.SaveLayer(hint, paint) : canvas.SaveLayer(paint);
            return;
        }

        if (bounded && !filtered && canvas.TotalMatrix is { Persp0: 0f, Persp1: 0f, Persp2: 1f } device) {
            SKRect mapped = device.MapRect(hint);
            if (Finite(mapped)) {
                SKMatrix44 matrix = canvas.TotalMatrix44;
                canvas.ResetMatrix();
                canvas.ClipRect(SKRect.Inflate(mapped, 1f, 1f));
                canvas.SetMatrix(in matrix);
            }
        }

        SKCanvasSaveLayerRec layer = new() { Paint = paint, Flags = Precision };
        _ = canvas.SaveLayer(in layer);
        GC.KeepAlive(paint);
    }

    internal void Group(ResourceLease resources, SKCanvas canvas, SKRect hint, float alpha = 1f, Option<(FillKey Key, SKImageFilter Filter)> filter = default,
        Option<SKBlender> blend = default, bool isolate = false) {
        Option<SKPaint> paint = alpha < 1f || filter.IsSome || blend.IsSome
            ? Some(LayerPaints.GetOrAdd(resources, (alpha, filter.Map(static held => held.Key), blend), () => SkiaColors.Tagged(
                new SKPaint { ImageFilter = filter.Map(static held => held.Filter).ValueUnsafe(), Blender = blend.ValueUnsafe() }, new SKColorF(0f, 0f, 0f, alpha))))
            : None;
        if (isolate || paint.IsSome)
            Enter(canvas, hint, paint.ValueUnsafe(), filter.IsSome);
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
                Disposables.DisposeAll(graph.Filter(static filter => !ReferenceEquals(filter, s_source)).Map<Action>(static filter => filter.Dispose));
            }
        }));

    // --- [PAINTS]

    internal SKPaint Stroke(ResourceLease resources, Stroke stroke, SKColorF color, float width, uint ordinal, float clock, Option<SKBlender> blend) {
        Seq<PathEffect> pattern = stroke.Pattern(ordinal);
        float at = pattern.Exists(static effect => effect.Timed) ? clock : 0f;
        return Strokes.GetOrAdd(resources, (stroke.Cap, stroke.Join, stroke.MiterLimit, pattern, color, width, at, blend), () => {
            using SKPathEffect? effect = PathEffect.Compose(pattern, width, at).ValueUnsafe();
            return SkiaColors.Tagged(new SKPaint {
                IsAntialias = true, Style = SKPaintStyle.Stroke, StrokeWidth = width,
                StrokeCap = stroke.Cap, StrokeJoin = stroke.Join, StrokeMiter = stroke.MiterLimit, PathEffect = effect, Blender = blend.ValueUnsafe(),
            }, color);
        });
    }

    internal SKPaint FadeMask(ResourceLease resources, (SKPoint From, SKPoint To, float Start, float End) fade)
        => Fades.GetOrAdd(resources, fade, () => SKShader.CreateLinearGradient(
            fade.From, fade.To,
            [fade.Start > 0f ? SKColors.Transparent : SKColors.Black, SKColors.Black, SKColors.Black, fade.End > 0f ? SKColors.Transparent : SKColors.Black],
            [0f, fade.Start, 1f - fade.End, 1f], SKShaderTileMode.Clamp).Using(static shader => new SKPaint { Shader = shader, BlendMode = SKBlendMode.DstIn }));

    internal Option<SKPaint> Tint(ResourceLease resources, Icon.Art source, Func<Option<SKColorF>> color)
        => source.Tinted
            ? color().Map(tint => Tints.GetOrAdd(resources, tint, () => tint.Tinting().Using(static filter => new SKPaint { ColorFilter = filter })))
            : None;

    internal SKPaint Solid(ResourceLease resources, SKColorF color, Option<SKBlender> blend)
        => Solids.GetOrAdd(resources, (color, blend), () => SkiaColors.Tagged(new SKPaint { IsAntialias = true, Blender = blend.ValueUnsafe() }, color));

    internal (Typeset Set, Inking Ink, Typeset CaretSet) Draft(ResourceLease resources, LayoutNode.Text layout, TextSelection selection)
        => Drafts.GetOrAdd(resources, (layout, selection), () => {
            Passage laid = layout.Typeset.Paragraph.Passage;
            View.Text written = layout.Written with { Spans = [selection.Text] };
            (Passage passage, Inking ink) = Typesetting.Composed(laid.Shaping, layout.Inner, written, Some(selection), laid.Culture);
            Typeset set = Sized(passage);
            Typeset caret = selection.Text.Length is 0 && written.Placeholder.IsSome
                ? Sized(Typesetting.Composed(laid.Shaping, layout.Inner, written with { Placeholder = None }, Some(selection), laid.Culture).Passage)
                : set;
            return (set, ink, caret);

            Typeset Sized(Passage draft) => laid == draft ? layout.Typeset : new Paragraph(draft).At(layout.Typeset.Width);
        });

    internal SKPaint GlyphPaint(ResourceLease resources, SKColorF color, float width = 0f, float sigma = 0f, float dashLength = 0f)
        => (width is > 0f and < float.PositiveInfinity ? width : 0f,
            sigma is > 0f and < float.PositiveInfinity ? sigma : 0f,
            dashLength is > 0f and < float.PositiveInfinity ? dashLength : 0f) switch {
                (0f, 0f, 0f) => Solid(resources, color, None),
                (var w, var s, var d) => GlyphPaints.GetOrAdd(resources, (color, w, s, d), () => {
                    using SKMaskFilter? blur = s > 0f ? SKMaskFilter.CreateBlur(SKBlurStyle.Normal, s) : null;
                    using SKPathEffect? dash = d > 0f ? SKPathEffect.CreateDash([d, d], d) : null;
                    return SkiaColors.Tagged(new SKPaint {
                        IsAntialias = true,
                        Style = w > 0f ? SKPaintStyle.Stroke : SKPaintStyle.Fill,
                        StrokeWidth = w, StrokeCap = SKStrokeCap.Square, StrokeJoin = SKStrokeJoin.Round, MaskFilter = blur, PathEffect = dash,
                    }, color);
                }),
            };

    internal Option<SKPicture> Glyph(ResourceLease resources, OutlineKey key, SKColorF color)
        => Outline.Keyed(this, resources, key).Map(outline => Glyphs.GetOrAdd(resources, (key, color),
            () => Recorded(key.Frame, canvas => outline.Draw(canvas, Solid(resources, color, None)))));

    // --- [IMAGES]

    internal (SKImage Image, SKRect SourceRect, SKSamplingOptions Sampling) PrepareImage(ResourceLease resources, SKImage source, SKRect crop, SKMatrix toDevice,
        ImageRendering rendering) {
        float density = Scales(toDevice, crop).Minimum;
        SKSamplingOptions sampling = density > 1f ? rendering.Magnification : rendering.Minification;
        if (_device is PaintDevice.Raster && sampling.IsAniso)
            sampling = density < 1f ? new(SKFilterMode.Linear, SKMipmapMode.Linear) : ImageRendering.WithoutMipmaps(sampling);

        SKRectI bounds = source.Info.Rect;
        SKRectI subset = SKRectI.Intersect(SKRectI.Ceiling(crop, outwards: true), bounds);
        bool filtered = sampling.UseCubic || sampling.IsAniso || sampling.Filter is not SKFilterMode.Nearest || sampling.Mipmap is not SKMipmapMode.None;
        Option<SKImage> isolated = filtered && !subset.IsEmpty && subset != bounds
            ? Crops.GetOrAdd(resources, (source.UniqueId, subset), () => Optional(Cropped(source, subset)))
            : None;
        SKImage image = isolated.IfNone(source);
        SKRect area = isolated.IsSome ? NodePlace.Absolute(crop, new SKPoint(-subset.Left, -subset.Top)) : crop;
        bool mipmapped = rendering.PrefersMipmaps(density);
        Option<SKImage> uploaded = (_device is PaintDevice.Graphite or PaintDevice.Ganesh { Context: GRContext }) && (!image.IsTextureBacked || mipmapped)
            ? Uploads.GetOrAdd(resources, (image.UniqueId, mipmapped), () => Optional(_device switch {
                PaintDevice.Graphite graphite => image.ToTextureImage(graphite.Recorder, mipmapped),
                PaintDevice.Ganesh { Context: GRContext context } => image.ToTextureImage(context, mipmapped),
                PaintDevice.Raster or PaintDevice.Ganesh => null,
            }).Filter(texture => !ReferenceEquals(texture, image)))
            : None;
        return (uploaded.IfNone(image), area, sampling);
    }

    private SKImage? Cropped(SKImage source, SKRectI subset) {
        if (!source.IsTextureBacked)
            return source.Subset(subset);

        if (_device is PaintDevice.Ganesh { Context: var context })
            return source.Subset(context, subset);

        using SKSurface? surface = Offscreen(source.Info.WithSize(subset.Size));
        surface?.Canvas.DrawImage(source, -subset.Left, -subset.Top, SKSamplingOptions.Default);
        return surface?.Snapshot();
    }

    internal static float Tier(float density)
        => density is > 0f and < float.PositiveInfinity ? MathF.ScaleB(1f, MathF.ILogB(density * (1f - Slack)) + 1) : 0f;

    internal static (float Minimum, float Maximum) Scales(SKMatrix map, SKRect rect) {
        if (map is { Persp0: 0f, Persp1: 0f, Persp2: 1f })
            return ScaleOf(map.ScaleX, map.SkewY, map.SkewX, map.ScaleY);

        ReadOnlySpan<SKPoint> samples = [rect.Location, new(rect.Right, rect.Top), new(rect.Left, rect.Bottom), new(rect.Right, rect.Bottom), new(rect.MidX, rect.MidY)];
        (double near, double far) = (double.PositiveInfinity, double.NegativeInfinity);
        (float minimum, float maximum) = (float.PositiveInfinity, 0f);
        foreach (SKPoint at in samples) {
            double w = (double)map.Persp0 * at.X + (double)map.Persp1 * at.Y + map.Persp2;
            double x = ((double)map.ScaleX * at.X + (double)map.SkewX * at.Y + map.TransX) / w;
            double y = ((double)map.SkewY * at.X + (double)map.ScaleY * at.Y + map.TransY) / w;
            (float low, float high) = ScaleOf((map.ScaleX - x * map.Persp0) / w, (map.SkewY - y * map.Persp0) / w,
                (map.SkewX - x * map.Persp1) / w, (map.ScaleY - y * map.Persp1) / w);
            (near, far) = (double.Min(near, w), double.Max(far, w));
            (minimum, maximum) = (float.Min(minimum, low), float.Max(maximum, high));
        }

        return near <= 0d && far >= 0d ? (0f, float.MaxValue) : (minimum, maximum);

        static (float Minimum, float Maximum) ScaleOf(double xx, double xy, double yx, double yy) {
            double largest = (double.Hypot(xx + yy, xy - yx) + double.Hypot(xx - yy, xy + yx)) * 0.5d;
            return largest is > 0d and < double.PositiveInfinity
                ? (float.Min((float)(double.Abs(xx * yy - xy * yx) / largest), float.MaxValue), float.Min((float)largest, float.MaxValue))
                : (0f, 0f);
        }
    }

    // --- [OFFSCREENS]

    internal static SKPicture Recorded(SKRect cull, Action<SKCanvas> draw, bool useRTree = false) {
        using SKPictureRecorder recorder = new();
        draw(recorder.BeginRecording(cull, useRTree));
        return recorder.EndRecording();
    }

    internal Option<SKImage> Rasterized(SKSize size, float scale, SKColorType type, Action<SKCanvas> draw, bool raw = false) {
        SKSizeI pixels = Composition.Pixels(size, scale);
        if (pixels.IsEmpty)
            return None;

        using SKSurface? surface = Offscreen(new SKImageInfo(pixels.Width, pixels.Height, type, SKAlphaType.Premul, raw ? null : Boundary.Destination));
        return Optional(surface).Map(held => {
            held.Canvas.Scale(scale);
            draw(held.Canvas);
            return held.Snapshot();
        });
    }

    private SKSurface? Offscreen(SKImageInfo info)
        => _device switch {
            PaintDevice.Raster => SKSurface.Create(info, properties),
            PaintDevice.Ganesh { Context: var context } => SKSurface.Create(context, budgeted: true, info, properties),
            PaintDevice.Graphite { Recorder: var recorder } => SKSurface.Create(recorder, info, properties),
        };

    // --- [RETENTION]

    internal async Task PrefetchAsync(Painting painting, float scale, Action? invalidate, CancellationToken cancellation) {
        using ResourceLease lease = painting.Retain();
        using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(cancellation, _stopping);
        SKMatrix scaled = SKMatrix.CreateScale(scale, scale);
        await Parallel.ForEachAsync(
            painting.Roots.Bind(static root => root.Preorder)
                .Choose(layout => layout.View.Case<View.Image>().Bind(image => Requested(painting, layout, image, scaled)))
                .Filter(static key => !key.Source.Animated).Distinct(),
            linked.Token,
            (key, stopping) => {
                bool created = false;
                Fin<Unit> ready = Decoded.Use(key, () => Decoding.DecodeStill(key, stopping).Map(decoded => {
                    created = true;
                    return decoded;
                }), static _ => unit);
                if (created && ready.IsSucc && !stopping.IsCancellationRequested)
                    invalidate?.Invoke();

                return ValueTask.CompletedTask;
            }).ConfigureAwait(false);
    }

    internal Fin<PaintAssets> Retain(ResourceLease resources, Painting painting, SKMatrix device) {
        pool.Trim(painting.Now);
        float headroom = painting.Root.Cascade.Theme.Host.Headroom is > 1f and < float.PositiveInfinity and var reach ? reach : 1f;
        if (Boundary.Headroom.CompareTo(headroom) is not 0)
            Boundary = ColorBoundary.Of(Boundary.Destination, target.ColorType, headroom);

        Seq<LayoutNode> roots = painting.Roots;
        SceneAssets scene = _retained.Filter(held => held.Roots == roots).IfNone(() => Scene(roots));
        _retained = Some(scene);
        Decoding media = _media.GetOrAdd(painting.Shaping, static (shaping, format) => new Decoding(format, shaping), target);
        HashMap<LayoutNode, DecodedKey> requests = toHashMap(scene.Images.Choose(held =>
            Requested(painting, held.Layout, held.Image, device).Map(key => (held.Layout, key))));
        return (scene.Art.Values.ToSeq().Distinct().Traverse(key => Arts.GetOrAdd(resources, (painting.Shaping, key), () => media.Load(key)).Map(art => (key, art))).As(),
                requests.Values.ToSeq().Distinct().Traverse(key => Decoded.GetOrAdd(resources, key, () => Decoding.Decode(key)).Map(frames => (key, frames))).As(),
                scene.Images.Choose(static held => held.Image.Source is ImageSource.Backed backed ? Some(backed) : None).Distinct()
                    .Traverse(source => Pictures.GetOrAdd(resources, source, static backed => backed.Retain().ToFin(Fault.Of(SkiaReason.Unreadable, backed.Info)),
                        lease => lease.Open(_device).Bind(image => Detached ? image.Using(CopyRaster) : image)).Map(image => (source, image))).As(),
                PinStillImages(resources, scene.Images))
            .Apply((arts, decoded, opened, _) => {
                HashMap<ArtKey, LoadedArtwork> loaded = toHashMap(arts);
                HashMap<DecodedKey, Decoded> frames = toHashMap(decoded);
                return new PaintAssets(
                    toHashMap(scene.Art.AsIterable().ToSeq().Choose(pair => loaded.Find(pair.Value).Map(art => (pair.Key, (pair.Value, art))))),
                    toHashMap(requests.AsIterable().ToSeq().Choose(pair => frames.Find(pair.Value).Map(image => (pair.Key, image)))),
                    toHashMap(opened));
            }).As();
    }

    private static Option<DecodedKey> Requested(Painting painting, LayoutNode layout, View.Image image, SKMatrix device) {
        if (image.Source is not ImageSource.Encoded encoded)
            return None;

        SKMatrix placement = painting.PlacementIndex.Bind(places => places.At(layout.Path))
            .Filter(placed => ReferenceEquals(placed.Layout, layout))
            .Map(static placed => placed.Place.Transform.PreConcat(SKMatrix.CreateTranslation(placed.Frame.Left, placed.Frame.Top)))
            .IfNone(() => layout.Transform.IfNone(SKMatrix.Identity));
        return Decoding.Requested(layout, image, encoded,
            float.Min(Scales(device, painting.Bounds).Maximum * Tier(Scales(placement, layout.ContentBox).Maximum), float.MaxValue));
    }

    private static Fin<SKImage> CopyRaster(SKImage image) {
        SKImageInfo info = image.Info;
        using SKBitmap bitmap = new();
        if (!bitmap.TryAllocPixels(info) || !image.ReadPixels(info, bitmap.GetPixels(), bitmap.RowBytes, 0, 0))
            return Fault.Of(SkiaReason.Refused, info);

        bitmap.SetImmutable();
        return Optional(SKImage.FromBitmap(bitmap)).ToFin(Fault.Of(SkiaReason.Refused, info));
    }

    private static Fin<Unit> PinStillImages(ResourceLease resources, Seq<(LayoutNode Layout, View.Image Image)> images)
        => images.Choose(static held => held.Image.Source is ImageSource.Still still ? Some(still) : None).Distinct().FoldM(unit, (_, still) => still.Retain()
            .ToFin(Fault.Of(SkiaReason.Unreadable, still.Info)).Map(held => {
                resources.Pin(held);
                return unit;
            })).As();

    private static SceneAssets Scene(Seq<LayoutNode> roots) {
        Seq<LayoutNode> drawn = roots.Bind(static root => root.Preorder).Strict();
        return new(roots,
            toHashMap(from layout in drawn
                      from art in layout.Artwork.Distinct()
                      select ((layout, art), Keyed(layout, art))),
            drawn.Choose(layout => layout.View.Case<View.Image>().Map(image => (layout, image))).Strict());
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

    internal Option<SKPicture> ArtFrame(ResourceLease resources, Shaping shaping, ArtKey key, LoadedArtwork art, NodaTime.Duration now)
        => art.Sample(now).Match(
            Some: frame => ArtFrames.GetOrAdd(resources, (shaping, key, frame), () => art.Frame(frame)),
            None: () => art.Frame(0d));

    internal void RequireLive() => ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed), this);

    public void Dispose() {
        if (!Interlocked.Exchange(ref _disposed, value: true))
            Disposables.DisposeAll([_shutdown.Cancel, _shutdown.Dispose, .. pool.Slots.Map<Action>(static slot => slot.Dispose)]);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal readonly ref struct CanvasScope : IDisposable {
    private readonly SKCanvas? _canvas;
    private readonly int _depth;

    internal CanvasScope(SKCanvas canvas, bool save = true) {
        if (save)
            (_canvas, _depth) = (canvas, canvas.Save());
    }

    public void Dispose() {
        if (_canvas is not null && _canvas.Handle != nint.Zero)
            _canvas.RestoreToCount(_depth);
    }
}

internal static class Disposables {
    internal static void DisposeAll(Seq<Action> actions) {
        Seq<Error> errors = actions.Choose(static action => Try.lift(action).Run().Match(
            Succ: static _ => Option<Error>.None,
            Fail: static error => Some(error))).Strict();
        if (!errors.IsEmpty)
            throw (errors.Count is 1 ? errors[0] : Error.Many(errors)).ToException();
    }

    extension<T>(T resource) where T : IDisposable {
        internal TResult Using<TResult>(Func<T, TResult> use) {
            using (resource) return use(resource);
        }
    }
}
