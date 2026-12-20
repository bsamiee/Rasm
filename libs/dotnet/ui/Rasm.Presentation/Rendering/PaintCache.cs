using System.Collections.Generic;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using SkiaSharp;
using SkiaSharp.Skottie;
using Topten.RichTextKit;
using Wacton.Unicolour;

namespace Rasm.Presentation.Rendering;

public sealed class ResourceLease : IDisposable {
    private static readonly AsyncLocal<ResourceLease?> s_current = new();
    private readonly Lock _gate = new();
    private Dictionary<object, IDisposable>? _held = [with(ReferenceEqualityComparer.Instance)];

    internal static ResourceLease? Current => s_current.Value;

    internal IDisposable Scope() {
        ResourceLease? prior = s_current.Value;
        s_current.Value = this;
        return new Binding(prior);
    }

    internal void Pin(IDisposable resource) => Pin(resource, resource);

    internal void Pin(IDisposable resource, object identity) {
        bool retained;
        lock (_gate)
            retained = _held?.TryAdd(identity, resource) is true;

        if (!retained)
            resource.Dispose();
    }

    public void Dispose() {
        Dictionary<object, IDisposable>? held;
        lock (_gate) {
            held = _held;
            _held = null;
        }

        Optional(held).Iter(static resources => toSeq(resources.Values).Iter(static resource => resource.Dispose()));
    }

    private sealed class Binding(ResourceLease? prior) : IDisposable {
        public void Dispose() => s_current.Value = prior;
    }
}

internal sealed class CacheEntry<TValue>(TValue value, Action release) : IDisposable {
    internal TValue Value { get; } = value;

    public void Dispose() => release();
}

internal sealed class Slot<TKey, TValue> : IDisposable where TKey : notnull where TValue : notnull {
    private readonly Action<TValue> _release;
    private readonly Func<TValue, long> _weight;
    private readonly long _maxBytes;
    private readonly IScopedCache<TKey, CacheEntry<TValue>> _cache;
    private long _totalBytes;

    internal Slot(Action<TValue> release, int capacity = 512, long maxBytes = 64L * 1024L * 1024L, long maxIdleMs = 30_000L, Func<TValue, long>? weight = null) {
        (_release, _maxBytes) = (release, maxBytes);
        _weight = weight ?? (static value => value switch {
            SKImage image => image.Info.BytesSize64,
            SKPicture picture => picture.ApproximateBytesUsed,
            SKPath path => path.PointCount * 8L + path.VerbCount + 128L,
            Outline outline => outline.ApproximateBytes,
            Decoded decoded => decoded.ApproximateBytes,
            LoadedMedia media => media.ApproximateBytes,
            SKTextBlob => 2048L,
            SKImageFilter => 512L,
            _ => 256L,
        });
        _cache = new ConcurrentLruBuilder<TKey, CacheEntry<TValue>>()
            .WithCapacity(capacity)
            .WithExpireAfterAccess(TimeSpan.FromMilliseconds(maxIdleMs))
            .AsScopedCache()
            .WithAtomicGetOrAdd()
            .Build();
    }

    internal bool Contains(TKey key) {
        if (!_cache.ScopedTryGet(key, out Lifetime<CacheEntry<TValue>>? lease))
            return false;

        lease.Dispose();
        return true;
    }

    internal TValue GetOrAdd(TKey key, Func<TValue> make)
        => Hold(_cache.ScopedGetOrAdd(key, _ => new Scoped<CacheEntry<TValue>>(Entry(make()))));

    internal Fin<TValue> GetOrAdd(TKey key, Func<Fin<TValue>> make)
        => Try.lift(() => Hold(Acquire(key, make))).Run();

    internal Fin<TResult> Use<TResult>(TKey key, Func<Fin<TValue>> make, Func<TValue, TResult> project)
        => Try.lift(() => Acquire(key, make).Using(lease => project(lease.Value.Value))).Run();

    internal Fin<TValue> GetOrAdd<TOwner>(TKey key, Func<TKey, Fin<TOwner>> acquire, Func<TOwner, Fin<TValue>> make)
        where TOwner : IDisposable
        => Try.lift(() => Hold(_cache.ScopedGetOrAdd(key, lookup => new Scoped<CacheEntry<TValue>>(
            acquire(lookup).Bind(owner => Try.lift(() => make(owner)).Run().BiMap(
                Succ: value => Entry(value, owner),
                Fail: error => owner.Using(_ => error))).ThrowIfFail())))).Run();

    internal void Store(TKey key, TValue value) {
        bool adopted = false;
        try {
            using Lifetime<CacheEntry<TValue>> lease = _cache.ScopedGetOrAdd(key, _ => {
                adopted = true;
                return new Scoped<CacheEntry<TValue>>(Entry(value));
            });
        } finally {
            if (!adopted)
                _release(value);
        }
    }

    private CacheEntry<TValue> Entry(TValue value, IDisposable? owner = null) {
        long bytes = long.Max(64L, _weight(value));
        _ = Interlocked.Add(ref _totalBytes, bytes);
        return new(value, () => {
            try {
                _release(value);
            } finally {
                owner?.Dispose();
                _ = Interlocked.Add(ref _totalBytes, -bytes);
            }
        });
    }

    private Lifetime<CacheEntry<TValue>> Acquire(TKey key, Func<Fin<TValue>> make)
        => _cache.ScopedGetOrAdd(key, _ => new Scoped<CacheEntry<TValue>>(Entry(make().ThrowIfFail())));

    private static TValue Hold(Lifetime<CacheEntry<TValue>> lease) {
        CacheEntry<TValue> entry = lease.Value;
        if (ResourceLease.Current is { } active)
            active.Pin(lease, entry);
        else
            lease.Dispose();

        return entry.Value;
    }

    internal void Trim() {
        long live = Volatile.Read(ref _totalBytes);
        if (live > _maxBytes && _cache.Policy.Eviction is { HasValue: true, Value: { } eviction })
            eviction.Trim((int)Math.Ceiling(_cache.Count * (1d - (double)_maxBytes / live)));
    }

    public void Dispose() => _cache.Clear();
}

internal sealed record SubtreePictureKey(LayoutNode Root, float Headroom, SKMatrix Device);

internal sealed class PaintCache : IDisposable {

    // --- [STATE]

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
        Raster = new TextRasterOptions(
            Edging: properties.PixelGeometry is SKPixelGeometry.Unknown ? SKFontEdging.Antialias : SKFontEdging.SubpixelAntialias,
            Hinting: properties.IsUseDeviceIndependentFonts ? SKFontHinting.None : SKFontHinting.Slight,
            SubpixelPositioning: true);
        _slots = [TextOutlines, Outlines, Interiors, Contours, Levels, Arts, Decoded, SubtreePictures, Sprites, Labels, Slopes, Pictures, Uploads, Downsamples,
            Filters, Brushes, Valued, Dots, Stamps, Fields, Glyphs, MotionFrames, Shadows, Casts, Strokes, Fades, LayerPaints, Tints, Solids,
            Drafts, TextBlobs, GlyphPaints, TextRules, BackdropFilters, GlassRims];
    }

    internal PaintDevice Device { get; }
    internal TextRasterOptions Raster { get; }
    internal SKColorSpace Space { get; }
    internal ColorBoundary Boundary { get; private set; }
    internal SKCanvasSaveLayerRecFlags Precision => _target.BytesPerPixel < 8 && Boundary.NeedsExtendedLayer ? SKCanvasSaveLayerRecFlags.F16ColorType : SKCanvasSaveLayerRecFlags.None;

    internal void ConfigureHeadroom(float headroom) {
        float clamped = headroom is > 1f and < float.PositiveInfinity ? headroom : 1f;
        if (Boundary.Headroom.CompareTo(clamped) is not 0)
            Boundary = ColorBoundary.Of(Space, _target.ColorType, clamped);
    }

    internal Option<SKTextBlob> Blob(Typeset.Run run) => TextBlobs.GetOrAdd(run, () => Positioned(run));

    private Option<SKTextBlob> Positioned(Typeset.Run run) {
        using SKFont font = new(run.Typeface, run.FontSize) { Edging = Raster.Edging, Hinting = Raster.Hinting, Subpixel = Raster.SubpixelPositioning, LinearMetrics = true };
        using SKTextBlobBuilder builder = new();
        builder.AddPositionedRun(run.Glyphs.Span, font, run.Positions.Span);
        return Optional(builder.Build());
    }

    // --- [SCALE_INDEPENDENT_SLOTS]

    internal Slot<Typeset, SKPath> TextOutlines { get; } = new(Release, capacity: 256, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 30_000L);
    internal Slot<OutlineKey, Outline> Outlines { get; } = new(Release, capacity: 1024, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 30_000L);
    internal Slot<MarkKey, Outline.Traced> Interiors { get; } = new(Release, capacity: 256, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 30_000L);
    internal Slot<MarkKey, Outline.Traced> Contours { get; } = new(Release, capacity: 256, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 30_000L);
    internal Slot<MarkKey, Seq<(int Step, Outline.Traced Cells)>> Levels { get; } = new(
        static value => value.Iter(static level => level.Cells.Dispose()),
        capacity: 128, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 30_000L,
        weight: static value => value.Sum(static item => item.Cells.ApproximateBytes));
    private Slot<(Shaping Shaping, ArtKey Key), LoadedMedia> Arts { get; } = new(Release, capacity: 256, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 60_000L);
    private Slot<DecodedKey, Decoded> Decoded { get; } = new(Release, capacity: 128, maxBytes: 128L * 1024L * 1024L, maxIdleMs: 60_000L);
    internal Slot<SubtreePictureKey, SKPicture> SubtreePictures { get; } = new(Release, capacity: 128, maxBytes: 48L * 1024L * 1024L, maxIdleMs: 30_000L);

    // --- [DEVICE_SPECIFIC_SLOTS]

    private Slot<Typeset.Run, Option<SKTextBlob>> TextBlobs { get; } = new(Release, capacity: 1024, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 15_000L,
        weight: static held => held.Map(static _ => 2048L).IfNone(64L));
    internal Slot<(LayoutNode Layout, Option<Marker> Marker, float Diameter, float Scale, NodaTime.Duration At), Option<SKImage>> Sprites { get; } = new(Release, capacity: 256, maxBytes: 32L * 1024L * 1024L,
        maxIdleMs: 20_000L, weight: static held => held.Map(static img => img.Info.BytesSize64).IfNone(64L));
    internal Slot<(Typeset Set, MarkKey Mark, float Offset), Option<SKTextBlob>> Labels { get; } = new(Release, capacity: 256, maxBytes: 8L * 1024L * 1024L, maxIdleMs: 20_000L);
    internal Slot<(Outline Shape, float Scale), Option<Material.Image>> Slopes { get; } = new(
        static value => value.Iter(static map => map.Source.Dispose()),
        capacity: 64, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 20_000L,
        weight: static held => held.Map(static map => map.Source.Info.BytesSize64).IfNone(64L));
    private Slot<ImageSource.Backed, SKImage> Pictures { get; } = new(Release, capacity: 64, maxBytes: 128L * 1024L * 1024L, maxIdleMs: 20_000L);
    private Slot<(object Source, uint ImageId), Option<SKImage>> Uploads { get; } = new(Release, capacity: 128, maxBytes: 128L * 1024L * 1024L,
        maxIdleMs: 15_000L, weight: static held => held.Map(static img => img.Info.BytesSize64 * 4L / 3L).IfNone(64L));
    private Slot<(object Source, uint ImageId, SKSizeI Pixels), Option<SKImage>> Downsamples { get; } = new(Release, capacity: 128, maxBytes: 64L * 1024L * 1024L,
        maxIdleMs: 15_000L, weight: static held => held.Map(static img => img.Info.BytesSize64).IfNone(64L));
    internal Slot<FillKey, Option<SKImageFilter>> Filters { get; } = new(Release, capacity: 256, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 10_000L);
    internal Slot<FillKey, Option<SKPaint>> Brushes { get; } = new(Release, capacity: 512, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 10_000L);
    internal Slot<(LayoutNode Layout, SKImage Source, SKRect Crop, SKRect Target, SKSamplingOptions Sampling), Option<SKPaint>> Valued { get; } = new(Release, capacity: 128, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 10_000L);
    internal Slot<(MarkKey Mark, Seq<SKPaint> Paints), SKPicture> Dots { get; } = new(Release, capacity: 128, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 15_000L);
    internal Slot<(LayoutNode Layout, MarkKey Mark, Option<Marker> Marker, SKColorF Color, NodaTime.Duration At), Option<SKPicture>> Stamps { get; } = new(Release, capacity: 128, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 15_000L,
        weight: static held => held.Map(static pic => 1L * pic.ApproximateBytesUsed).IfNone(64L));
    internal Slot<(LayoutNode Layout, MarkKey Mark, Option<SKColorF> Lead), Option<SKPicture>> Fields { get; } = new(Release, capacity: 128, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 15_000L,
        weight: static held => held.Map(static pic => 1L * pic.ApproximateBytesUsed).IfNone(64L));
    private Slot<(OutlineKey Key, SKColorF Color), SKPicture> Glyphs { get; } = new(Release, capacity: 512, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 15_000L);
    private Slot<(Animation Motion, double Frame), SKPicture> MotionFrames { get; } = new(Release, capacity: 64, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 5_000L);
    private Slot<(Shadow Shadow, SKColorF Color), SKPaint> Shadows { get; } = new(Release, capacity: 256, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L);
    private Slot<Seq<(Shadow Shadow, SKColorF Color)>, SKPaint> Casts { get; } = new(Release, capacity: 128, maxBytes: 8L * 1024L * 1024L, maxIdleMs: 10_000L);
    private Slot<(Stroke Stroke, SKColorF Color, float Width, uint Ordinal, float Clock, Option<SKBlender> Blend), SKPaint> Strokes { get; } = new(Release, capacity: 512, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L);
    private Slot<(SKPoint From, SKPoint To, float Start, float End), SKPaint> Fades { get; } = new(Release, capacity: 128, maxBytes: 2L * 1024L * 1024L, maxIdleMs: 10_000L);
    private Slot<(float Alpha, Option<SKImageFilter> Filter, Option<SKBlender> Blend), SKPaint> LayerPaints { get; } = new(Release, capacity: 256, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L);
    private Slot<SKColorF, SKPaint> Tints { get; } = new(Release, capacity: 256, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L);
    private Slot<(SKColorF Color, Option<SKBlender> Blend), SKPaint> Solids { get; } = new(Release, capacity: 512, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L);
    private Slot<(LayoutNode.Text Layout, TextSelection Selection), (Typeset Set, Inking Ink)> Drafts { get; } = new(static _ => { }, capacity: 64, maxBytes: 8L * 1024L * 1024L, maxIdleMs: 10_000L);
    private Slot<(SKColorF Color, float Width, float Blur, float Dash), SKPaint> GlyphPaints { get; } = new(Release, capacity: 512, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L);
    internal Slot<(Typeset Set, int Run, UnderlineStyle Underline, StrikeThroughStyle Strike),
        Seq<(float Position, float Weight, bool Dashed, bool Underline, Seq<(float Start, float End)> Segments)>> TextRules { get; } = new(static _ => { }, capacity: 512, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L);
    internal Slot<(FillKey Fill, Backdrop Backdrop, Option<Material.Image> Map), Option<SKImageFilter>> BackdropFilters { get; } = new(Release, capacity: 128, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 10_000L);
    internal Slot<(GlassStyle Style, bool Dark, Material.Image Map, SKRect Frame), Option<SKPaint>> GlassRims { get; } = new(Release, capacity: 128, maxBytes: 8L * 1024L * 1024L, maxIdleMs: 10_000L);

    private static void Release(IDisposable held) => held.Dispose();

    private static void Release<T>(Option<T> held) where T : IDisposable => held.Iter(static value => value.Dispose());

    // --- [LAYERS]

    internal void Group(SKCanvas canvas, SKRect hint, float alpha = 1f, Option<SKImageFilter> filter = default, Option<SKBlender> blend = default,
        bool isolate = false) {
        Option<SKPaint> paint = alpha < 1f || filter.IsSome || blend.IsSome
            ? Some(LayerPaints.GetOrAdd((alpha, filter, blend), () => SkiaColors.Tagged(
                new SKPaint { ImageFilter = filter.ValueUnsafe(), Blender = blend.ValueUnsafe() }, new SKColorF(0f, 0f, 0f, alpha))))
            : None;
        if (isolate || paint.IsSome)
            Layering.Enter(canvas, hint, paint.ValueUnsafe(), Precision);
    }

    internal Option<SKPaint> Cast(Seq<(Shadow Shadow, SKColorF Color)> stack)
        => Some(stack).Filter(static held => !held.IsEmpty).Map(_ => Casts.GetOrAdd(stack, () => {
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

    internal SKPaint Shadowed((Shadow Shadow, SKColorF Color) held)
        => Shadows.GetOrAdd(held, () => {
            using SKMaskFilter? blur = held.Shadow.Blur > 0f ? SKMaskFilter.CreateBlur(SKBlurStyle.Normal, held.Shadow.Blur) : null;
            return SkiaColors.Tagged(new SKPaint { IsAntialias = true, MaskFilter = blur }, held.Color);
        });

    // --- [PAINTS]

    internal SKPaint Stroke(Stroke stroke, SKColorF color, float width, uint ordinal, float clock, Option<SKBlender> blend)
        => Strokes.GetOrAdd((stroke, color, width, ordinal, stroke.Timed ? clock : 0f, blend), () => {
            using SKPathEffect? effect = (stroke.Patterns.IsEmpty ? [] : stroke.Patterns[(int)(ordinal % (uint)stroke.Patterns.Count)])
                .Choose(pattern => Optional(pattern.Effect(width, clock)))
                .Fold(Option<SKPathEffect>.None, static (inner, outer) =>
                    Some(inner.Map(held => held.Using(under => outer.Using(over => SKPathEffect.CreateCompose(over, under)))).IfNone(outer))).ValueUnsafe();
            return SkiaColors.Tagged(new SKPaint {
                IsAntialias = true, Style = SKPaintStyle.Stroke, StrokeWidth = width,
                StrokeCap = stroke.Cap, StrokeJoin = stroke.Join, PathEffect = effect, Blender = blend.ValueUnsafe(),
            }, color);
        });

    internal SKPaint FadeMask((SKPoint From, SKPoint To, float Start, float End) fade)
        => Fades.GetOrAdd(fade, () => SKShader.CreateLinearGradient(fade.From, fade.To, [SKColors.Transparent, SKColors.Black, SKColors.Black, SKColors.Transparent],
            [0f, fade.Start, 1f - fade.End, 1f], SKShaderTileMode.Clamp).Using(static shader => new SKPaint { Shader = shader, BlendMode = SKBlendMode.DstIn }));

    internal Option<SKPaint> Tint(Icon.Art source, Func<Option<SKColorF>> color)
        => source.Tinted
            ? color().Map(tint => Tints.GetOrAdd(tint, () => tint.Tinting().Using(static filter => new SKPaint { ColorFilter = filter })))
            : None;

    internal SKPaint Solid(SKColorF color, Option<SKBlender> blend)
        => Solids.GetOrAdd((color, blend), () => SkiaColors.Tagged(new SKPaint { IsAntialias = true, Blender = blend.ValueUnsafe() }, color));

    internal (Typeset Set, Inking Ink) Draft(LayoutNode.Text layout, TextSelection selection, Shaping shaping)
        => Drafts.GetOrAdd((layout, selection), () => {
            (Passage passage, Inking ink) = Typesetting.Composed(shaping, layout.Inner, layout.Written with { Spans = [selection.Text] },
                Some(selection), layout.Cascade.Theme.Host.Format.Culture);
            Typeset set = layout.Typeset.Paragraph.Passage == passage ? layout.Typeset : new Paragraph(passage).At(layout.Typeset.Width);
            return (set, ink);
        });

    internal SKPaint GlyphPaint(SKColorF color, float width = 0f, float sigma = 0f, float dashLength = 0f)
        => GlyphPaints.GetOrAdd((color, width, sigma, dashLength), () => {
            using SKMaskFilter? blur = sigma > 0f ? SKMaskFilter.CreateBlur(SKBlurStyle.Normal, sigma) : null;
            using SKPathEffect? dash = dashLength > 0f ? SKPathEffect.CreateDash([dashLength, dashLength], dashLength) : null;
            return SkiaColors.Tagged(new SKPaint {
                IsAntialias = Raster.Edging is not SKFontEdging.Alias,
                Style = width > 0f ? SKPaintStyle.Stroke : SKPaintStyle.Fill,
                StrokeWidth = width, StrokeCap = SKStrokeCap.Square, StrokeJoin = SKStrokeJoin.Round, MaskFilter = blur, PathEffect = dash,
            }, color);
        });

    internal Option<SKPicture> Glyph(OutlineKey key, SKColorF color)
        => Outline.Keyed(Outlines, key).ToOption().Map(outline => Glyphs.GetOrAdd((key, color), () => Recorded(key.Frame, canvas => outline.Draw(canvas, Solid(color, None)))));

    // --- [IMAGES]

    internal (SKImage Image, SKRect SourceRect, SKSamplingOptions Sampling) PrepareImage(ImageSource origin, SKImage source, SKRect crop, SKRect target,
        SKMatrix device, ImageRendering rendering, bool resample) {
        SKMatrix map = device.PreConcat(ImageFit.Mapping(crop, target));
        (float density, SKSize axes) = SamplingScale(map, crop);
        Option<(SKImage Image, SKRect SourceRect, SKSamplingOptions Sampling)> preferred = Device switch {
            PaintDevice.Raster when resample && crop == SKRect.Create(source.Width, source.Height) && rendering.WantsDownsample(density)
                => RasterTier(origin, source, axes),
            PaintDevice.Raster => None,
            PaintDevice.Ganesh or PaintDevice.Graphite when rendering.PrefersMipmaps(density) => Mipmapped(origin, source)
                .Map(image => (image, crop, rendering.Sampling(density, hasMipmaps: true))),
            PaintDevice.Ganesh or PaintDevice.Graphite => None,
        };
        return preferred.IfNone((source, crop, rendering.Sampling(density)));
    }

    private Option<SKImage> Mipmapped(ImageSource origin, SKImage source)
        => Uploads.GetOrAdd((origin.Identity, source.UniqueId), () => Optional(Device switch {
            PaintDevice.Graphite { Recorder: var recorder } => source.ToTextureImage(recorder, mipmapped: true),
            PaintDevice.Ganesh { Context: GRContext context } => source.ToTextureImage(context, mipmapped: true, budgeted: true),
            PaintDevice.Ganesh or PaintDevice.Raster => null,
        }).Filter(upload => !ReferenceEquals(upload, source))) || Optional(source).Filter(static held => held.IsTextureBacked);

    private Option<(SKImage Image, SKRect SourceRect, SKSamplingOptions Sampling)> RasterTier(ImageSource origin, SKImage source, SKSize axes) {
        SKSizeI pixels = new(Tier(source.Width, axes.Width), Tier(source.Height, axes.Height));
        return source.Info.Size == pixels
            ? None
            : Downsamples.GetOrAdd((origin.Identity, source.UniqueId, pixels), () => Downsampled(source, pixels))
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
                    published = !_disposed && !cancellation.IsCancellationRequested;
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

    internal Fin<PaintAssets> Retain(Painting painting, float scale) {
        ConfigureHeadroom(painting.Root.Cascade.Theme.Host.Headroom);
        TrimPictures();
        Seq<LayoutNode> roots = painting.Roots;
        SceneAssets scene = _retained.Filter(held => held.Roots == roots).IfNone(() => Scene(painting, roots));
        _retained = Some(scene);
        Decoding media = _media.GetValue(painting.Shaping, shaping => new Decoding(_target, shaping, info => Optional(Offscreen(info))));
        HashMap<LayoutNode, DecodedKey> requests = toHashMap(scene.Images.Choose(held =>
            from encoded in Optional(held.Image.Source as ImageSource.Encoded)
            select (held.Layout, Decoding.Requested(held.Layout, held.Image, encoded, scale))));
        return (scene.Art.Values.ToSeq().Distinct().Traverse(key => Arts.GetOrAdd((painting.Shaping, key), () => media.Load(key)).Map(art => (key, art))).As(),
                requests.Values.ToSeq().Distinct().Traverse(key => DecodedFor(key, media).Map(frames => (key, frames))).As(),
                scene.Images.Choose(static held => Optional(held.Image.Source as ImageSource.Backed)).Distinct()
                    .Traverse(source => Pictures.GetOrAdd(source, static backed => backed.Retain().ToFin(Fault.Of(PresentationReason.Unreadable, backed.Info)),
                        lease => lease.Open(Device)).Map(image => (source, image))).As(),
                PinStillImages(scene.Images))
            .Apply((arts, decoded, opened, _) => {
                HashMap<ArtKey, LoadedMedia> loaded = toHashMap(arts);
                HashMap<DecodedKey, Decoded> frames = toHashMap(decoded);
                return new PaintAssets(
                    toHashMap(scene.Art.AsIterable().ToSeq().Choose(pair => loaded.Find(pair.Value).Map(art => (pair.Key, art)))),
                    toHashMap(requests.AsIterable().ToSeq().Choose(pair => frames.Find(pair.Value).Map(image => (pair.Key, image)))),
                    toHashMap(opened), scene.Series);
            }).As();
    }

    private Fin<Decoded> DecodedFor(DecodedKey key, Decoding media) {
        lock (_decodeGate)
            return Decoded.GetOrAdd(key, () => media.Decode(key));
    }

    private static Fin<Unit> PinStillImages(Seq<(LayoutNode Layout, View.Image Image)> images)
        => ResourceLease.Current is { } lease
            ? images.Choose(static held => Optional(held.Image.Source as ImageSource.Still)).Distinct().FoldM(unit, (_, still) => still.Retain()
                .ToFin(Fault.Of(PresentationReason.Unreadable, still.Info)).Map(held => fun(() => lease.Pin(held))())).As()
            : unit;

    private static SceneAssets Scene(Painting painting, Seq<LayoutNode> roots) {
        Seq<LayoutNode> drawn = roots.Bind(static root => root.Preorder).Strict();
        return new(roots,
            toHashMap(from layout in drawn
                      from art in Icons(layout).Choose(static icon => Optional(icon as Icon.Art)).Distinct()
                      select ((layout, art), Keyed(layout, art))),
            drawn.Choose(layout => layout.View.Case<View.Image>().Map(image => (layout, image))).Strict(),
            painting.Root.Cascade.Theme.Series((int)drawn.Choose(static layout => layout.View.Style.Series).Map(static held => held.Ordinal + 1u).Max(0u)));
    }

    private static Seq<Icon> Icons(LayoutNode layout)
        => layout.View.Case<View.Glyph>().Map(static glyph => glyph.Icon).ToSeq() + layout.Style.Inputs.Arts
            + layout.View.Traced.ToSeq().Bind(static figure => figure.Art).Map(static marker => marker.Icon);

    private static ArtKey Keyed(LayoutNode layout, Icon.Art art)
        => art.Animated
            ? new ArtKey.Lottie(art, art.Shaded(layout.Inner.Background))
            : new ArtKey.Vector(art, art.Shaded(layout.Inner.Background),
                art.Tinted ? None : layout.Style.Color(layout.Style.Text).Map(static color => (SKColor)color),
                toHashMap(toSeq(art.Classes.AsIterable()).Choose(pair => layout.Style.Color(pair.Value).Map(color => (pair.Key, (SKColor)color)))),
                toHashMap(from row in Decoding.Keywords
                          from color in layout.Style.Color(row.Token).ToSeq()
                          from keyword in row.Keywords
                          select (keyword, (SKColor)color)));

    internal void TrimPictures() {
        lock (_decodeGate)
            Decoded.Trim();

        Pictures.Trim();
        Uploads.Trim();
        Downsamples.Trim();
        SubtreePictures.Trim();
    }

    internal Option<SKPicture> ArtFrame(LoadedMedia media, NodaTime.Duration now)
        => media switch {
            LoadedMedia.Lottie lottie => MotionFrame(lottie, now),
            LoadedMedia.Svg svg => SvgFrame(svg, now),
        };

    private Option<SKPicture> MotionFrame(LoadedMedia.Lottie lottie, NodaTime.Duration now) {
        double frame = lottie.FrameAt(now);
        return Some(MotionFrames.GetOrAdd((lottie.Motion, frame), () => {
            SKRect bounds = SKRect.Create(lottie.Motion.Size);
            lottie.Motion.SeekFrame(frame);
            return Recorded(bounds, canvas => lottie.Motion.Render(canvas, bounds));
        }));
    }

    private static Option<SKPicture> SvgFrame(LoadedMedia.Svg svg, NodaTime.Duration now) {
        _ = svg.Seek(now);
        return svg.Still;
    }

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

        _shutdown.Cancel();
        _shutdown.Dispose();
        _slots.Iter(static slot => slot.Dispose());
    }
}

internal sealed record SceneAssets(
    Seq<LayoutNode> Roots,
    HashMap<(LayoutNode Layout, Icon.Art Source), ArtKey> Art,
    Seq<(LayoutNode Layout, View.Image Image)> Images,
    Seq<Unicolour> Series);

internal sealed record PaintAssets(
    HashMap<(LayoutNode Layout, Icon.Art Source), LoadedMedia> Art,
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
