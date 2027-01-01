using System.Runtime.CompilerServices;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class SceneAssets(Seq<LayoutNode> roots, HashMap<(LayoutNode Layout, Icon.Art Source), ArtKey> art, Seq<(LayoutNode Layout, View.Image Image)> images) {
    internal Seq<LayoutNode> Roots { get; } = roots;
    internal HashMap<(LayoutNode Layout, Icon.Art Source), ArtKey> Art { get; } = art;
    internal Seq<ArtKey> Keys { get; } = art.Values.ToSeq().Distinct().Strict();
    internal Seq<ImageSource> Pictures { get; } = images.Map(static held => held.Image.Source).Filter(static source => source is not ImageSource.Encoded).Distinct().Strict();
    internal Seq<(LayoutNode Layout, View.Image Image)> Encoded { get; } = images.Filter(static held => held.Image.Source is ImageSource.Encoded).Strict();
}

internal sealed record PaintAssets(SceneAssets Scene, HashMap<ArtKey, LoadedArtwork> Art, HashMap<LayoutNode, DecodedKey> Requests, HashMap<DecodedKey, Decoded> Encoded,
    HashMap<ImageSource, SKImage> Pictures) {
    internal Option<SKImage> Frame(ResourceLease resources, LayoutNode layout, View.Image image, NodaTime.Duration now)
        => image.Source switch {
            ImageSource.Still or ImageSource.Backed => Pictures.Find(image.Source),
            ImageSource.Encoded => Requests.Find(layout).Bind(Encoded.Find).Map(frames => frames.At(resources, now)),
        };
}

internal sealed class PaintCache(PaintDevice backend, SKImageInfo target, SKSurfaceProperties properties, ResourcePool pool, bool detached = false) : IDisposable {
    private const float Slack = 1f / 1024f;

    private static readonly SKImageFilter s_source = SKImageFilter.CreateOffset(0f, 0f);
    internal static SKPaint SourcePaint { get; } = new() { BlendMode = SKBlendMode.Src };

    private readonly ConditionalWeakTable<FontCatalog, Decoding> _media = [];
    private bool _disposed;
    private readonly ConditionalWeakTable<LayoutNode, SceneAssets> _scenes = [];

    internal ColorBoundary Boundary { get; private set; } = ColorBoundary.Of(target.ColorSpace ?? SkiaColors.Srgb, target.ColorType, 1f);

    internal ResourceCache<TextLayout, Outline> Letters { get; } = new(Release, pool, static (_, outline) => Bytes(outline.Path));
    internal ResourceCache<OutlineKey, Outline> Outlines { get; } = new(Release, pool, static (_, outline) => Bytes(outline.Path));
    internal ResourceCache<(MarkKey Mark, bool Interior), Outline> Traces { get; } = new(Release, pool, static (_, outline) => Bytes(outline.Path));
    internal ResourceCache<(Outline Shape, StrokeLine Line), SKPath> Dashes { get; } = new(Release, pool, static (_, path) => Bytes(path));

    internal ResourceCache<MarkKey, Seq<(int Step, Outline Cells)>> Levels { get; } = new(
        static value => Disposables.DisposeAll(value.Map<Action>(static level => level.Cells.Dispose)), pool, static (_, levels) => levels.Sum(static level => Bytes(level.Cells.Path)));

    internal ResourceCache<(LayoutNode Root, float Headroom, SKMatrix Device), SKPicture> SubtreePictures { get; } = new(Release, pool, static (_, picture) => picture.ApproximateBytesUsed);
    internal ResourceCache<(View.Canvas Drawing, SKSize Size), SKPicture> Drawings { get; } = new(Release, pool, static (_, picture) => picture.ApproximateBytesUsed);

    private ResourceCache<(FontCatalog Fonts, ArtKey Key), LoadedArtwork> Arts { get; } = new(Release, pool, static (_, art) => art.ApproximateBytes);
    private ResourceCache<DecodedKey, Decoded> Decoded { get; } = new(Release, pool, static (_, frames) => frames.ApproximateBytes);

    internal ResourceCache<(LayoutNode Layout, Option<Marker> Marker, float Diameter, float Density, double Sample), Option<SKImage>> Sprites { get; } =
        new(Release, pool, static (_, sprite) => sprite.Map(Bytes).IfNone(0L));
    internal ResourceCache<(TextLayout Set, MarkKey Mark, float Offset), Option<SKTextBlob>> Labels { get; } = new(Release, pool, static (key, blob) =>
        blob.IsSome ? key.Set.Glyphs.Sum(static held => (long)held.Run.Glyphs.Length) * (sizeof(ushort) + Unsafe.SizeOf<SKRotationScaleMatrix>()) : 0L);

    internal ResourceCache<(OutlineKey Outline, float Density, float Sigma), Option<Paint.Image>> Slopes { get; } = new(
        static value => value.Iter(static map => map.Source.Dispose()), pool, static (_, slope) => slope.Map(static map => Bytes(map.Source)).IfNone(0L));

    internal ResourceCache<(FillKey Fill, Option<(Backdrop Backdrop, Option<uint> SlopeId)> Behind), Option<SKImageFilter>> Filters { get; } = new(Release, pool);
    internal ResourceCache<(FillKey Fill, Paint Source, Option<StrokeLine> Line, float Alpha), Option<SKPaint>> Brushes { get; } = new(Release, pool);

    internal ResourceCache<(ColorRamp Scale, uint ImageId, SKRect Crop, SKRect Target, SKSamplingOptions Sampling, bool Extended),
        Option<SKPaint>> Valued { get; } = new(Release, pool);

    internal ResourceCache<MarkPicture, Option<SKPicture>> Marks { get; } = new(Release, pool, static (key, picture) =>
        picture.Map(held => held.ApproximateBytesUsed + (key.Mark is { Figure: Figure.Field field, Frame.Plane.Separable: true }
            ? field.CellFormat.BytesSize64 : 0L)).IfNone(0L));

    private ResourceCache<ImageSource.Backed, (SKImage Image, IDisposable Owner)> Pictures { get; } = new(
        static held => Disposables.DisposeAll([held.Image.Dispose, held.Owner.Dispose]), pool, static (_, held) => Bytes(held.Image));
    private ResourceCache<(uint ImageId, Option<SKRectI> Subset, bool Mipmapped), Option<SKImage>> Prepared { get; } = new(Release, pool, static (_, image) => image.Map(Bytes).IfNone(0L));
    private ResourceCache<(OutlineKey Key, SKColorF Color), SKPicture> Glyphs { get; } = new(Release, pool, static (_, picture) => picture.ApproximateBytesUsed);
    private ResourceCache<(FontCatalog Fonts, ArtKey Key, double Sample), Option<SKPicture>> ArtFrames { get; } =
        new(Release, pool, static (_, picture) => picture.Map(static held => held.ApproximateBytesUsed).IfNone(0));
    private ResourceCache<Seq<(Shadow Shadow, SKColorF Color)>, SKPaint> Casts { get; } = new(Release, pool);
    private ResourceCache<(SKColorF Color, Option<SKBlender> Blend, float Blur, Option<StrokeLine> Line), SKPaint> Solids { get; } = new(Release, pool);
    private ResourceCache<(LayoutNode.Text Layout, string Text, Option<(int Start, int End)> Marked, Seq<ImeClause> Clauses),
        (TextLayout Set, Inking Ink, TextLayout CaretSet)> Drafts { get; } = new(release: null, pool);

    internal RenderCachePolicy Policy => pool.Policy;
    internal bool Detached => detached;
    internal SKSurfaceProperties Properties => properties;
    private SKCanvasSaveLayerRecFlags Precision => target.BytesPerPixel < 8 && Boundary.NeedsExtendedLayer ? SKCanvasSaveLayerRecFlags.F16ColorType : SKCanvasSaveLayerRecFlags.None;

    private static void Release(IDisposable held) => held.Dispose();
    private static void Release<T>(Option<T> held) where T : IDisposable => held.Iter(static value => value.Dispose());
    private static long Bytes(SKPath path) => (long)path.PointCount * Unsafe.SizeOf<SKPoint>() + path.VerbCount;
    private static long Bytes(SKImage image) => image.Info.BytesSize64 * (image.IsTextureBacked ? 4L : 3L) / 3L;

    // --- [LAYERS]

    internal void Enter(SKCanvas canvas, SKRect hint, SKPaint? paint, bool filtered) {
        bool bounded = Figure.HasArea(hint);
        if (Precision is SKCanvasSaveLayerRecFlags.None) {
            _ = bounded ? canvas.SaveLayer(hint, paint) : canvas.SaveLayer(paint);
            return;
        }

        if (bounded && !filtered && canvas.TotalMatrix is { Persp0: 0f, Persp1: 0f, Persp2: 1f } device) {
            SKRect mapped = device.MapRect(hint);
            if (Figure.Placeable(mapped)) {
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

    internal void Group(SKCanvas canvas, SKRect hint, float alpha = 1f, Option<SKImageFilter> filter = default, Option<SKBlender> blend = default, bool isolate = false) {
        using SKPaint? paint = alpha < 1f || filter.IsSome || blend.IsSome
            ? SkiaColors.Tagged(new SKPaint { ImageFilter = filter.ValueUnsafe(), Blender = blend.ValueUnsafe() }, new SKColorF(0f, 0f, 0f, alpha)) : null;
        if (isolate || paint is not null)
            Enter(canvas, hint, paint, filter.IsSome);
    }

    internal Option<SKPaint> Cast(ResourceLease resources, Seq<(Shadow Shadow, SKColorF Color)> stack)
        => stack.Head.Map(_ => Casts.GetOrAdd(resources, stack, () => {
            using ResourceLease layers = new();
            (Seq<(Shadow Shadow, SKColorF Color)> inside, Seq<(Shadow Shadow, SKColorF Color)> outside) = stack.Partition(static held => held.Shadow.Inside);
            using SKImageFilter merged = SKImageFilter.CreateMerge([.. outside.Map(Filtered), s_source, .. inside.Map(Filtered)]);
            return new SKPaint { ImageFilter = merged };

            SKImageFilter Filtered((Shadow Shadow, SKColorF Color) held) => layers.Pin(held.Shadow.Filtered(held.Color));
        }));

    // --- [PAINTS]

    internal SKPaint Solid(ResourceLease resources, SKColorF color, Option<SKBlender> blend = default, float blur = 0f, Option<StrokeLine> line = default)
        => Solids.GetOrAdd(resources, (color, blend, blur, line), () => {
            using SKMaskFilter? softened = blur > 0f ? SKMaskFilter.CreateBlur(SKBlurStyle.Normal, blur) : null;
            SKPaint paint = SkiaColors.Tagged(new SKPaint { IsAntialias = true, Blender = blend.ValueUnsafe(), MaskFilter = softened }, color);
            line.Iter(stroke => stroke.Styled(paint));
            return paint;
        });

    internal (TextLayout Set, Inking Ink, TextLayout CaretSet) Draft(ResourceLease resources, LayoutNode.Text layout, TextSelection selection)
        => Drafts.GetOrAdd(resources, (layout, selection.Text, selection.Marked, selection.Clauses), () => {
            View.Text written = layout.Written with { Spans = [selection.Text] };
            (TextLayout set, Inking ink) = Composed(written);
            return (set, ink, selection.Text.Length is 0 && written.Placeholder.IsSome ? Composed(written with { Placeholder = None }).Laid : set);

            (TextLayout Laid, Inking Inking) Composed(View.Text text) => Typesetting.Composed(layout.Typeset.Fonts, layout.Inner, text, Some(selection), layout.Typeset.Culture, layout.Typeset.Width);
        });

    internal Option<SKPicture> Glyph(ResourceLease resources, OutlineKey key, SKColorF color)
        => Glyphs.GetOrAdd(resources, (key, color), () => Outline.Keyed(this, resources, key)
            .Map(outline => Recorded(key.Frame, canvas => canvas.DrawPath(outline.Path, Solid(resources, color))))).ToOption();

    // --- [IMAGES]

    internal (SKImage Image, SKRect SourceRect, SKSamplingOptions Sampling) PrepareImage(ResourceLease resources, SKImage source, SKRect crop, SKMatrix toDevice,
        ImageRendering rendering) {
        float density = Scales(toDevice, crop).Minimum;
        SKSamplingOptions sampling = (density > 1f ? rendering.Magnification : rendering.Minification) switch {
            { IsAniso: true } when backend is PaintDevice.Raster => density < 1f ? rendering.RasterMinification : ImageRendering.Auto.Magnification,
            var requested => requested,
        };
        SKRectI bounds = source.Info.Rect;
        SKRectI subset = SKRectI.Intersect(SKRectI.Ceiling(crop, outwards: true), bounds);
        Option<SKImage> isolated = sampling != SKSamplingOptions.Default && !subset.IsEmpty && subset != bounds
            ? Ready(source, Some(subset), mips: false, () => Cropped(source, subset))
            : None;
        SKImage image = isolated.IfNone(source);
        SKRect area = isolated.IsSome ? NodePlace.Absolute(crop, new SKPoint(-subset.Left, -subset.Top)) : crop;
        bool mipmapped = rendering.PrefersMipmaps(density);
        Option<SKImage> uploaded = (backend is PaintDevice.Graphite or PaintDevice.Ganesh { Context: GRContext }) && (!image.IsTextureBacked || mipmapped)
            ? Ready(image, None, mipmapped, () => backend switch {
                PaintDevice.Graphite graphite => image.ToTextureImage(graphite.Recorder, mipmapped),
                PaintDevice.Ganesh { Context: GRContext context } => image.ToTextureImage(context, mipmapped),
                PaintDevice.Raster or PaintDevice.Ganesh => null,
            })
            : None;
        return (uploaded.IfNone(image), area, sampling);

        Option<SKImage> Ready(SKImage input, Option<SKRectI> region, bool mips, Func<SKImage?> prepare)
            => Prepared.GetOrAdd(resources, (input.UniqueId, region, mips), () =>
                Optional(prepare()).ToFin(Fault.Of(SkiaReason.Refused, input.Info)).Map(result => ReferenceEquals(result, input) ? None : Some(result)))
                .IfFail(static error => error.ForAllM(static leaf => leaf.HasReason(SkiaReason.Refused) ? Fin.Succ(unit) : leaf).As().IsSucc
                    ? None : throw error.ToException());
    }

    internal static float Tier(float density) => density is > 0f and < float.PositiveInfinity ? MathF.ScaleB(1f, MathF.ILogB(density * (1f - Slack)) + 1) : 0f;

    internal static (float Minimum, float Maximum) Scales(SKMatrix map, SKRect rect) {
        if (map is { Persp0: 0f, Persp1: 0f, Persp2: 1f })
            return ScaleOf(map.ScaleX, map.SkewY, map.SkewX, map.ScaleY);

        Seq<(double W, (float Minimum, float Maximum) Scale)> samples = Seq(rect.Location, new SKPoint(rect.Right, rect.Top), new SKPoint(rect.Left, rect.Bottom),
            new SKPoint(rect.Right, rect.Bottom), new SKPoint(rect.MidX, rect.MidY)).Map(at => {
                double w = (double)map.Persp0 * at.X + (double)map.Persp1 * at.Y + map.Persp2;
                double x = ((double)map.ScaleX * at.X + (double)map.SkewX * at.Y + map.TransX) / w;
                double y = ((double)map.SkewY * at.X + (double)map.ScaleY * at.Y + map.TransY) / w;
                return (w, ScaleOf((map.ScaleX - x * map.Persp0) / w, (map.SkewY - y * map.Persp0) / w, (map.SkewX - x * map.Persp1) / w, (map.ScaleY - y * map.Persp1) / w));
            }).Strict();
        return samples.ForAll(static held => held.W > 0d) || samples.ForAll(static held => held.W < 0d)
            ? (samples.Map(static held => held.Scale.Minimum).Min(float.PositiveInfinity), samples.Map(static held => held.Scale.Maximum).Max(0f)) : (0f, float.MaxValue);

        static (float Minimum, float Maximum) ScaleOf(double xx, double xy, double yx, double yy) {
            double largest = (double.Hypot(xx + yy, xy - yx) + double.Hypot(xx - yy, xy + yx)) * 0.5d;
            return largest is > 0d and < double.PositiveInfinity
                ? (float.Min((float)(double.Abs(xx * yy - xy * yx) / largest), float.MaxValue), float.Min((float)largest, float.MaxValue))
                : (0f, 0f);
        }
    }

    private SKImage? Cropped(SKImage source, SKRectI subset) {
        if (!source.IsTextureBacked)
            return source.Subset(subset);

        if (backend is PaintDevice.Ganesh { Context: var context })
            return source.Subset(context, subset);

        using SKSurface? surface = Offscreen(source.Info.WithSize(subset.Size));
        surface?.Canvas.DrawImage(source, -subset.Left, -subset.Top, SKSamplingOptions.Default);
        return surface?.Snapshot();
    }

    // --- [OFFSCREENS]

    internal static SKPicture Recorded(SKRect cull, Action<SKCanvas> draw, bool useRTree = false) {
        using SKPictureRecorder recorder = new();
        draw(recorder.BeginRecording(cull, useRTree));
        return recorder.EndRecording();
    }

    internal Option<SKImage> Rasterized(SKSize size, float scale, SKColorType type, Action<SKCanvas> draw, bool raw = false) {
        SKSizeI pixels = ViewRenderer.Pixels(size, scale);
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
        => backend switch {
            PaintDevice.Raster => SKSurface.Create(info, properties),
            PaintDevice.Ganesh { Context: var context } => SKSurface.Create(context, budgeted: true, info, properties),
            PaintDevice.Graphite { Recorder: var recorder } => SKSurface.Create(recorder, info, properties),
        };

    // --- [RETENTION]

    internal async Task PrefetchAsync(Painting painting, Seq<(LayoutNode Layout, View.Image Image)> images, float scale, Action invalidate, CancellationToken cancellation) {
        using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(cancellation, pool.Stopping);
        float density = float.IsFinite(scale) ? float.Abs(scale) : 0f;
        await Parallel.ForEachAsync(images.Choose(held => Requested(painting, held.Layout, held.Image, density)).Distinct(), linked.Token,
            (key, stopping) => {
                bool created = false;
                Fin<Unit> ready = Decoded.Use(key, () => {
                    created = true;
                    return Decoding.Decode(key, stopping);
                }, static _ => unit);
                if (created && ready.IsSucc && !stopping.IsCancellationRequested)
                    invalidate();

                return ValueTask.CompletedTask;
            }).ConfigureAwait(false);
    }

    internal Fin<PaintAssets> Retain(ResourceLease resources, Painting painting, SKMatrix device) {
        pool.Trim(painting.Now);
        float headroom = painting.Root.Cascade.Theme.Host.Headroom is > 1f and < float.PositiveInfinity and var reach ? reach : 1f;
        if (Boundary.Headroom.CompareTo(headroom) is not 0)
            Boundary = ColorBoundary.Of(Boundary.Destination, target.ColorType, headroom);

        Seq<LayoutNode> roots = painting.Roots;
        if (!_scenes.TryGetValue(painting.Root, out SceneAssets? scene) || scene.Roots != roots) {
            scene = new SceneAssets(roots, toHashMap(from root in roots
                                                     from layout in root.Preorder
                                                     from art in layout.Artwork.Distinct()
                                                     select ((layout, art), Keyed(layout, art))), painting.Images.Strict());
            _scenes.AddOrUpdate(painting.Root, scene);
        }

        float density = scene.Encoded.IsEmpty ? 0f : Scales(device, painting.Bounds).Maximum;
        HashMap<LayoutNode, DecodedKey> requests = toHashMap(scene.Encoded.Choose(held =>
            Requested(painting, held.Layout, held.Image, density).Map(key => (held.Layout, key))));
        return (scene.Keys.Traverse(key => Arts.GetOrAdd(resources, (painting.Fonts, key),
                    () => _media.GetOrAdd(painting.Fonts, static (fonts, format) => new Decoding(format, fonts), target).Load(key)).Map(art => (key, art))).As(),
                requests.Values.ToSeq().Distinct().Traverse(key => Frames(resources, key).Map(frames => (key, frames))).As(),
                scene.Pictures.Traverse(source => Opened(resources, source, painting.Now).Map(image => (source, image))).As())
            .Apply((arts, decoded, opened) => new PaintAssets(scene, toHashMap(arts), requests, toHashMap(decoded), toHashMap(opened))).As();
    }

    private Fin<Decoded> Frames(ResourceLease resources, DecodedKey key) => Decoded.GetOrAdd(resources, key, () => Decoding.Decode(key, CancellationToken.None));

    internal Fin<SKImage> Opened(ResourceLease resources, ImageSource source, NodaTime.Duration now)
        => source switch {
            ImageSource.Still still => still.Leased().Map(lease => resources.Pin(still, lease).Image),
            ImageSource.Backed backed => Pictures.GetOrAdd(resources, backed, () => backed.Leased().Transferring(owner =>
                backed.Open(backend).Bind(image => Detached ? image.Using(CopyRaster) : image).Map(image => (image, owner)))).Map(static held => held.Image),
            ImageSource.Encoded encoded => Frames(resources, new(encoded, encoded.Info.Size, SKSamplingOptions.Default)).Map(frames => frames.At(resources, now)),
        };

    internal Option<SKPicture> ArtFrame(ResourceLease resources, FontCatalog fonts, ArtKey key, LoadedArtwork art, NodaTime.Duration now)
        => art.Sample(now).Match(
            Some: frame => ArtFrames.GetOrAdd(resources, (fonts, key, frame), () => art.Frame(frame)),
            None: () => art.Frame(0d));

    private static Option<DecodedKey> Requested(Painting painting, LayoutNode layout, View.Image image, float density) {
        if (image.Source is not ImageSource.Encoded encoded || !ImageRules.FinitePositive(layout.ContentBox.Size))
            return None;

        SKMatrix placement = painting.PlacementIndex.Bind(places => places.At(layout.Path))
            .Filter(placed => ReferenceEquals(placed.Layout, layout))
            .Map(static placed => placed.Place.Transform.PreConcat(SKMatrix.CreateTranslation(placed.Frame.Left, placed.Frame.Top)))
            .IfNone(() => layout.Transform.IfNone(SKMatrix.Identity));
        float scale = float.Min(density * Tier(Scales(placement, layout.ContentBox).Maximum), float.MaxValue);
        ImageRules rules = image.Rules;
        SKSizeI native = encoded.Info.Size;
        SKSizeI requested = rules.ResolvePixels(layout.ContentBox.Size, scale, Some(native));
        SKSamplingOptions sampling = rules.Scale.IsSome ? SKSamplingOptions.Default : rules.Rendering.RasterMinification;
        SKSizeI pixels = encoded.Animated || sampling == SKSamplingOptions.Default
            ? rules.FootprintPolicy.Rasterized(native.Width, native.Height, 1f, Some(native))
            : requested;
        return requested.IsEmpty ? None : Some(new DecodedKey(encoded, pixels, pixels == native ? SKSamplingOptions.Default : sampling));
    }

    private static Fin<SKImage> CopyRaster(SKImage image) {
        SKImageInfo info = image.Info;
        using SKData pixels = SKData.Create(info.BytesSize64);
        return (image.ReadPixels(info, pixels.Data, info.RowBytes, 0, 0) ? Optional(SKImage.FromPixels(info, pixels)) : None)
            .ToFin(Fault.Of(SkiaReason.Refused, info));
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

    // --- [CLEANUP]

    internal void RequireLive() => ObjectDisposedException.ThrowIf(Volatile.Read(ref _disposed), this);

    public void Dispose() {
        if (!Interlocked.Exchange(ref _disposed, value: true)) {
            _scenes.Clear();
            pool.Dispose();
        }
    }
}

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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Disposables {
    internal static void DisposeAll(Seq<Action> actions) => _ = actions.Traverse(static action => Try.lift(action).Run()).As().ThrowIfFail();

    extension<T>(T resource) where T : IDisposable {
        internal TResult Using<TResult>(Func<T, TResult> use) {
            using (resource) return use(resource);
        }
    }
}
