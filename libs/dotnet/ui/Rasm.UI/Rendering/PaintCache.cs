using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SkiaSharp.Skottie;
using Topten.RichTextKit;
using Wacton.Unicolour;

namespace Rasm.UI.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface ISlot : IDisposable {
    public void Evict();
}

// --- [LEASES] --------------------------------------------------------------------------

public sealed class ResourceLease : IDisposable {
    private readonly ConcurrentQueue<IDisposable> _held = new();
    private int _disposed;

    internal void Pin(IDisposable resource) {
        if (Volatile.Read(ref _disposed) is 0) _held.Enqueue(resource);
        else resource.Dispose();
    }

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0) return;
        while (_held.TryDequeue(out IDisposable? held)) held.Dispose();
    }
}

internal sealed class CacheEntry<TValue>(TValue value, long bytes, Action<TValue> release, Action? relinquish, Action<long> account) : IDisposable {
    private long _touchedTick = Environment.TickCount64;
    private long _touchedGeneration;
    private int _disposed;

    internal TValue Value => value;
    internal long Bytes => bytes;
    internal long TouchedTick => Volatile.Read(ref _touchedTick);
    internal long TouchedGeneration => Volatile.Read(ref _touchedGeneration);

    internal void Touch(long generation) {
        Volatile.Write(ref _touchedTick, Environment.TickCount64);
        Volatile.Write(ref _touchedGeneration, generation);
    }

    public void Dispose() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0) return;
        try {
            release(value);
        } finally {
            try {
                relinquish?.Invoke();
            } finally {
                account(-bytes);
            }
        }
    }
}

internal sealed record DigestKey<TKey>(TKey Key) where TKey : notnull {
    private readonly int _hash = Key.GetHashCode();

    public bool Equals(DigestKey<TKey>? other) => other is not null && _hash == other._hash && EqualityComparer<TKey>.Default.Equals(Key, other.Key);

    public override int GetHashCode() => _hash;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Slot<TKey, TValue> : ISlot where TKey : notnull where TValue : notnull {
    private static readonly AsyncLocal<ResourceLease?> s_activeLease = new();

    private readonly Action<TValue> _release;
    private readonly Action<TKey>? _relinquish;
    private readonly Func<TValue, long> _weight;
    private readonly long _maxBytes;
    private readonly long _maxIdleMs;
    private readonly long _maxIdleGenerations;
    private readonly IScopedCache<DigestKey<TKey>, CacheEntry<TValue>> _cache;
    private long _totalBytes;
    private long _generation;

    internal Slot(Action<TValue> release, Action<TKey>? relinquish = null, int capacity = 512, long maxBytes = 64L * 1024L * 1024L,
        long maxIdleMs = 30_000L, long maxIdleGenerations = 4L, Func<TValue, long>? weight = null) {
        (_release, _relinquish, _maxBytes, _maxIdleMs, _maxIdleGenerations) = (release, relinquish, maxBytes, maxIdleMs, maxIdleGenerations);
        _weight = weight ?? Estimate;
        _cache = new ConcurrentLruBuilder<DigestKey<TKey>, CacheEntry<TValue>>()
            .WithCapacity(int.Max(8, capacity))
            .AsScopedCache()
            .WithAtomicGetOrAdd()
            .Build();
    }

    internal long TotalBytes => Volatile.Read(ref _totalBytes);

    internal static IDisposable BindLease(ResourceLease lease) {
        ResourceLease? prior = s_activeLease.Value;
        s_activeLease.Value = lease;
        return new LeaseBinding(prior);
    }

    internal Option<TValue> Find(TKey key)
        => TryLease(key).Map(static lease => HoldOrRelease(lease));

    internal Option<Lifetime<CacheEntry<TValue>>> TryLease(TKey key) {
        if (!_cache.ScopedTryGet(new DigestKey<TKey>(key), out Lifetime<CacheEntry<TValue>>? lease)) return None;
        lease.Value.Touch(Volatile.Read(ref _generation));
        return Some(lease);
    }

    internal TValue GetOrAdd(TKey key, Func<TValue> make) => HoldOrRelease(LeaseOrAdd(key, make));

    internal Lifetime<CacheEntry<TValue>> LeaseOrAdd(TKey key, Func<TValue> make) {
        long gen = Volatile.Read(ref _generation);
        DigestKey<TKey> hashed = new(key);
        Lifetime<CacheEntry<TValue>> lease = _cache.ScopedGetOrAdd(hashed, _ => {
            TValue made = make();
            long bytes = Math.Max(64L, _weight(made));
            Interlocked.Add(ref _totalBytes, bytes);
            CacheEntry<TValue> entry = new(made, bytes, _release, _relinquish is { } drop ? () => drop(key) : null, Account);
            entry.Touch(gen);
            return new Scoped<CacheEntry<TValue>>(entry);
        });
        lease.Value.Touch(gen);
        TrimIfHeavy();
        return lease;
    }

    internal Fin<TValue> GetOrAdd(TKey key, Func<Fin<TValue>> make)
        => TryLease(key).Match(
            Some: static lease => Fin.Succ(HoldOrRelease(lease)),
            None: () => make().Map(made => HoldOrRelease(LeaseOrAdd(key, () => made))));

    internal Fin<TValue> GetOrAdd(TKey key, Func<TKey, Fin<TKey>> acquire, Func<TKey, Fin<TValue>> make)
        => TryLease(key).Match(
            Some: static lease => Fin.Succ(HoldOrRelease(lease)),
            None: () => acquire(key).Bind(owner =>
                Try.lift(() => make(owner)).Run().BiMap(
                    Succ: value => InsertOwned(owner, value),
                    Fail: error => {
                        _relinquish?.Invoke(owner);
                        return error;
                    })));

    private TValue InsertOwned(TKey owner, TValue made) {
        long gen = Volatile.Read(ref _generation);
        DigestKey<TKey> hashed = new(owner);
        bool inserted = false;
        Lifetime<CacheEntry<TValue>> lease = _cache.ScopedGetOrAdd(hashed, _ => {
            inserted = true;
            long bytes = Math.Max(64L, _weight(made));
            Interlocked.Add(ref _totalBytes, bytes);
            CacheEntry<TValue> entry = new(made, bytes, _release, _relinquish is { } drop ? () => drop(owner) : null, Account);
            entry.Touch(gen);
            return new Scoped<CacheEntry<TValue>>(entry);
        });
        if (!inserted) {
            try { _release(made); } finally { _relinquish?.Invoke(owner); }
        }
        lease.Value.Touch(gen);
        TrimIfHeavy();
        return HoldOrRelease(lease);
    }

    internal bool TryInsert(TKey key, TValue made) {
        long gen = Volatile.Read(ref _generation);
        DigestKey<TKey> hashed = new(key);
        bool inserted = false;
        using Lifetime<CacheEntry<TValue>> lease = _cache.ScopedGetOrAdd(hashed, _ => {
            inserted = true;
            long bytes = Math.Max(64L, _weight(made));
            Interlocked.Add(ref _totalBytes, bytes);
            CacheEntry<TValue> entry = new(made, bytes, _release, _relinquish is { } drop ? () => drop(key) : null, Account);
            entry.Touch(gen);
            return new Scoped<CacheEntry<TValue>>(entry);
        });
        if (!inserted) _release(made);
        else TrimIfHeavy();
        return inserted;
    }

    public void Evict() {
        long gen = Interlocked.Increment(ref _generation);
        long now = Environment.TickCount64;
        List<(DigestKey<TKey> Key, long Tick)> candidates = [];
        foreach (KeyValuePair<DigestKey<TKey>, Scoped<CacheEntry<TValue>>> pair in _cache) {
            if (!pair.Value.TryCreateLifetime(out Lifetime<CacheEntry<TValue>>? probe)) continue;
            using (probe) {
                long idleGen = gen - probe.Value.TouchedGeneration;
                long idleMs = now - probe.Value.TouchedTick;
                if (idleGen >= _maxIdleGenerations || idleMs >= _maxIdleMs)
                    _cache.TryRemove(pair.Key);
                else
                    candidates.Add((pair.Key, probe.Value.TouchedTick));
            }
        }
        if (TotalBytes <= _maxBytes) return;
        candidates.Sort(static (a, b) => a.Tick.CompareTo(b.Tick));
        long target = _maxBytes * 3L / 4L;
        foreach ((DigestKey<TKey> key, long _) in candidates) {
            if (TotalBytes <= target) break;
            _cache.TryRemove(key);
        }
    }

    private void TrimIfHeavy() {
        if (TotalBytes <= _maxBytes) return;
        List<(DigestKey<TKey> Key, long Tick)> entries = [];
        foreach (KeyValuePair<DigestKey<TKey>, Scoped<CacheEntry<TValue>>> pair in _cache) {
            if (!pair.Value.TryCreateLifetime(out Lifetime<CacheEntry<TValue>>? probe)) continue;
            using (probe) entries.Add((pair.Key, probe.Value.TouchedTick));
        }
        entries.Sort(static (a, b) => a.Tick.CompareTo(b.Tick));
        long target = _maxBytes * 3L / 4L;
        foreach ((DigestKey<TKey> key, long _) in entries) {
            if (TotalBytes <= target) break;
            _cache.TryRemove(key);
        }
    }

    public void Dispose() => _cache.Clear();

    private void Account(long delta) => Interlocked.Add(ref _totalBytes, delta);

    private static TValue HoldOrRelease(Lifetime<CacheEntry<TValue>> lease) {
        TValue value = lease.Value.Value;
        if (s_activeLease.Value is { } active) active.Pin(lease);
        else lease.Dispose();
        return value;
    }

    private static long Estimate(TValue value)
        => value switch {
            SKImage image => Math.Max(1024L, image.Info.BytesSize64),
            SKPicture picture => Math.Max(1024L, picture.ApproximateBytesUsed),
            SKPath path => Math.Max(256L, (long)path.PointCount * 8L + path.VerbCount + 128L),
            Outline outline => outline.ApproximateBytes,
            Decoded decoded => decoded.ApproximateBytes,
            LoadedMedia media => media.ApproximateBytes,
            SKTextBlob => 2048L,
            SKPaint => 256L,
            SKImageFilter => 512L,
            _ => 256L,
        };

    private sealed class LeaseBinding(ResourceLease? prior) : IDisposable {
        public void Dispose() => s_activeLease.Value = prior;
    }
}

internal sealed record SubtreePictureKey(LayoutNode Root, SKColorSpace Space, SKPixelGeometry Geometry, float Headroom);

internal sealed class PaintCache : IDisposable {

    // --- [STATE]

    private static readonly SKImageFilter s_source = SKImageFilter.CreateOffset(0f, 0f);
    private static readonly SKSamplingOptions s_mitchell = new(SKCubicResampler.Mitchell);
    internal static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();

    private readonly PaintDevice _device;
    private readonly SKImageInfo _target;
    private readonly SKSurfaceProperties _properties;
    private readonly ConditionalWeakTable<Shaping, Decoding> _media = [];
    private readonly ConcurrentDictionary<DecodedKey, CancellationTokenSource> _inflight = new();
    private readonly Seq<ISlot> _independentSlots;
    private readonly Seq<ISlot> _deviceSlots;
    private readonly Seq<ISlot> _frameSlots;
    private Option<(Seq<LayoutNode> Roots, float Scale, HashMap<(LayoutNode Layout, Icon.Art Source), LoadedMedia> Art, Seq<Unicolour> Series)> _retained;
    private ColorBoundary _boundary;

    internal PaintCache(PaintDevice device, SKImageInfo target, SKSurfaceProperties properties) {
        (_device, _target, _properties) = (device, target, properties);
        Space = target.ColorSpace ?? s_srgb;
        _boundary = ColorBoundary.Of(Space, target.ColorType, 1f);
        Raster = new TextRasterOptions(
            Edging: properties.PixelGeometry is SKPixelGeometry.Unknown ? SKFontEdging.Antialias : SKFontEdging.SubpixelAntialias,
            Hinting: properties.IsUseDeviceIndependentFonts ? SKFontHinting.None : SKFontHinting.Slight,
            SubpixelPositioning: true);
        _independentSlots = [TextOutlines, Outlines, Interiors, Contours, Levels, Arts, Decoded, SubtreePictures];
        _deviceSlots = [Sprites, Labels, Slopes, Pictures, Uploads, Downsamples];
        _frameSlots = [Filters, Brushes, Valued, Dots, Stamps, Fields, Glyphs, MotionFrames, Shadows, Casts, Strokes, Fades, Opacities, Tints, Solids,
            Drafts, TextBlobs, GlyphPaints, TextRules, BackdropFilters, GlassRims];
    }

    internal PaintDevice Device => _device;
    internal TextRasterOptions Raster { get; }
    internal SKColorSpace Space { get; }
    internal ColorBoundary Boundary => _boundary;
    internal int TargetBytesPerPixel => _target.BytesPerPixel;
    internal bool SupportsLcdText => _properties.PixelGeometry is not SKPixelGeometry.Unknown;
    internal SKPixelGeometry PixelGeometry => _properties.PixelGeometry;
    internal SKCanvasSaveLayerRecFlags Precision => _target.BytesPerPixel < 8 && _boundary.NeedsExtendedLayer ? SKCanvasSaveLayerRecFlags.F16ColorType : SKCanvasSaveLayerRecFlags.None;
    internal Seq<Unicolour> Series => _retained.Map(static held => held.Series).IfNone([]);

    internal void ConfigureHeadroom(float headroom) {
        float clamped = float.Max(1f, headroom);
        if (_boundary.Headroom.CompareTo(clamped) is not 0) _boundary = ColorBoundary.Of(Space, _target.ColorType, clamped);
    }

    internal Option<SKTextBlob> Blob(Typeset.Run run) => TextBlobs.GetOrAdd(run, () => Positioned(run));

    private Option<SKTextBlob> Positioned(Typeset.Run run) {
        using SKFont font = new(run.Typeface, run.FontSize) { Edging = Raster.Edging, Hinting = Raster.Hinting, Subpixel = Raster.SubpixelPositioning };
        using SKTextBlobBuilder builder = new();
        builder.AddPositionedRun(run.Glyphs.Span, font, run.Positions.Span);
        return Optional(builder.Build());
    }

    // --- [SCALE-INDEPENDENT SLOTS]

    internal Slot<Typeset, SKPath> TextOutlines { get; } = new(Release, capacity: 256, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 30_000L, maxIdleGenerations: 6L);
    internal Slot<OutlineKey, Outline> Outlines { get; } = new(Release, capacity: 1024, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 30_000L, maxIdleGenerations: 6L);
    internal Slot<MarkKey, Outline.Traced> Interiors { get; } = new(Release, capacity: 256, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 30_000L, maxIdleGenerations: 6L);
    internal Slot<MarkKey, Outline.Traced> Contours { get; } = new(Release, capacity: 256, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 30_000L, maxIdleGenerations: 6L);
    internal Slot<MarkKey, Seq<(int Step, Outline.Traced Cells)>> Levels { get; } = new(
        static value => value.Iter(static level => level.Cells.Dispose()),
        capacity: 128, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 30_000L, maxIdleGenerations: 6L,
        weight: static value => value.Sum(static item => item.Cells.ApproximateBytes));
    private Slot<ArtKey, LoadedMedia> Arts { get; } = new(Release, capacity: 256, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 60_000L, maxIdleGenerations: 8L);
    private Slot<DecodedKey, Decoded> Decoded { get; } = new(Release, capacity: 128, maxBytes: 128L * 1024L * 1024L, maxIdleMs: 60_000L, maxIdleGenerations: 8L);
    internal Slot<SubtreePictureKey, SKPicture> SubtreePictures { get; } = new(Release, capacity: 128, maxBytes: 48L * 1024L * 1024L, maxIdleMs: 30_000L, maxIdleGenerations: 6L);

    // --- [DEVICE-SPECIFIC SLOTS]

    private Slot<Typeset.Run, Option<SKTextBlob>> TextBlobs { get; } = new(Release, capacity: 1024, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 15_000L, maxIdleGenerations: 3L,
        weight: static held => held.Map(static _ => 2048L).IfNone(64L));
    internal Slot<(LayoutNode Layout, Option<Marker> Marker, float Diameter, float Scale), Option<SKImage>> Sprites { get; } = new(Release, capacity: 256, maxBytes: 32L * 1024L * 1024L,
        maxIdleMs: 20_000L, maxIdleGenerations: 4L, weight: static held => held.Map(static img => img.Info.BytesSize64).IfNone(64L));
    internal Slot<(Typeset Set, MarkKey Mark, float Offset), Option<SKTextBlob>> Labels { get; } = new(Release, capacity: 256, maxBytes: 8L * 1024L * 1024L, maxIdleMs: 20_000L, maxIdleGenerations: 4L);
    internal Slot<(Outline Shape, float Scale), Option<Material.Image>> Slopes { get; } = new(
        static value => value.Iter(static map => map.Source.Dispose()),
        capacity: 64, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 20_000L, maxIdleGenerations: 4L,
        weight: static held => held.Map(static map => map.Source.Info.BytesSize64).IfNone(64L));
    private Slot<ImageSource.Backed, SKImage> Pictures { get; } = new(Release, Release, capacity: 64, maxBytes: 128L * 1024L * 1024L, maxIdleMs: 20_000L, maxIdleGenerations: 4L);
    private Slot<(long Generation, uint ImageId, bool Mipmapped), Option<SKImage>> Uploads { get; } = new(Release, capacity: 128, maxBytes: 128L * 1024L * 1024L,
        maxIdleMs: 15_000L, maxIdleGenerations: 4L, weight: static held => held.Map(static img => img.Info.BytesSize64 * 4L / 3L).IfNone(64L));
    private Slot<(long Generation, uint ImageId, SKSizeI Pixels), Option<SKImage>> Downsamples { get; } = new(Release, capacity: 128, maxBytes: 64L * 1024L * 1024L,
        maxIdleMs: 15_000L, maxIdleGenerations: 4L, weight: static held => held.Map(static img => img.Info.BytesSize64).IfNone(64L));
    internal Slot<FillKey, Option<SKImageFilter>> Filters { get; } = new(Release, capacity: 256, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    internal Slot<FillKey, Option<SKPaint>> Brushes { get; } = new(Release, capacity: 512, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    internal Slot<(LayoutNode Layout, SKImage Source, SKRect Target, SKSamplingOptions Sampling), Option<SKPaint>> Valued { get; } = new(Release, capacity: 128, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    internal Slot<(MarkKey Mark, Seq<SKPaint> Paints), SKPicture> Dots { get; } = new(Release, capacity: 128, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 15_000L, maxIdleGenerations: 2L);
    internal Slot<(LayoutNode Layout, MarkKey Mark, Option<Marker> Marker, SKColorF Color), Option<SKPicture>> Stamps { get; } = new(Release, capacity: 128, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 15_000L, maxIdleGenerations: 2L,
        weight: static held => held.Map(static pic => pic.ApproximateBytesUsed).IfNone(64L));
    internal Slot<(LayoutNode Layout, MarkKey Mark, Option<SKColorF> Lead), Option<SKPicture>> Fields { get; } = new(Release, capacity: 128, maxBytes: 32L * 1024L * 1024L, maxIdleMs: 15_000L, maxIdleGenerations: 2L,
        weight: static held => held.Map(static pic => pic.ApproximateBytesUsed).IfNone(64L));
    private Slot<(OutlineKey Key, SKColorF Color), SKPicture> Glyphs { get; } = new(Release, capacity: 512, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 15_000L, maxIdleGenerations: 3L);
    private Slot<(Animation Motion, NodaTime.Duration At), SKPicture> MotionFrames { get; } = new(Release, capacity: 64, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 5_000L, maxIdleGenerations: 2L);
    private Slot<(Shadow Shadow, SKColorF Color), SKPaint> Shadows { get; } = new(Release, capacity: 256, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    private Slot<(Seq<(Shadow Shadow, SKColorF Color)> Stack, SKColorSpace Space), SKPaint> Casts { get; } = new(Release, capacity: 128, maxBytes: 8L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    private Slot<(Stroke Stroke, SKColorF Color, float Width, uint Ordinal, float Clock, Option<SKBlender> Blend), SKPaint> Strokes { get; } = new(Release, capacity: 512, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    private Slot<(SKPoint From, SKPoint To, float Start, float End), SKPaint> Fades { get; } = new(Release, capacity: 128, maxBytes: 2L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    private Slot<(float Alpha, Option<SKImageFilter> Filter), SKPaint> Opacities { get; } = new(Release, capacity: 256, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    private Slot<SKColorF, SKPaint> Tints { get; } = new(Release, capacity: 256, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    private Slot<(SKColorF Color, Option<SKBlender> Blend), SKPaint> Solids { get; } = new(Release, capacity: 512, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    private Slot<(LayoutNode.Text Layout, TextSelection Selection), (Typeset Set, Inking Ink)> Drafts { get; } = new(static _ => { }, capacity: 64, maxBytes: 8L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    private Slot<(SKColorF Color, float Width, float Blur, float Dash), SKPaint> GlyphPaints { get; } = new(Release, capacity: 512, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    internal Slot<(Typeset Set, int Run, UnderlineStyle Underline, StrikeThroughStyle Strike),
        Seq<(float Position, float Weight, bool Dashed, bool Underline, Seq<(float Start, float End)> Segments)>> TextRules { get; } = new(static _ => { }, capacity: 512, maxBytes: 4L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    internal Slot<(FillKey Fill, Backdrop Backdrop, Option<Material.Image> Map), Option<SKImageFilter>> BackdropFilters { get; } = new(Release, capacity: 128, maxBytes: 16L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);
    internal Slot<(GlassStyle Style, bool Dark, Material.Image Map, SKRect Frame), Option<SKPaint>> GlassRims { get; } = new(Release, capacity: 128, maxBytes: 8L * 1024L * 1024L, maxIdleMs: 10_000L, maxIdleGenerations: 2L);

    internal static Lifetime<CacheEntry<TValue>> LeaseGeometry<TKey, TValue>(Slot<TKey, TValue> slot, TKey key, Func<TValue> make) where TKey : notnull where TValue : notnull
        => slot.LeaseOrAdd(key, make);

    internal static Lifetime<CacheEntry<TValue>> LeasePaint<TKey, TValue>(Slot<TKey, TValue> slot, TKey key, Func<TValue> make) where TKey : notnull where TValue : notnull
        => slot.LeaseOrAdd(key, make);

    private static void Release(IDisposable held) => held.Dispose();

    private static void Release<T>(Option<T> held) where T : IDisposable => held.Iter(static value => value.Dispose());

    // --- [LAYERS]

    internal Option<SKPaint> Opacity(float alpha, Option<SKImageFilter> filter)
        => alpha < 1f || filter.IsSome ? Some(Opacities.GetOrAdd((alpha, filter),
            () => SkiaColors.Tagged(new SKPaint { ImageFilter = filter.ValueUnsafe() }, new SKColorF(0f, 0f, 0f, alpha)))) : None;

    internal Option<SKCanvasSaveLayerRecFlags> IsolationFlags(Painting painting)
        => painting.Blends ? Some(Layering.FlagsFor(this, 1f, hasFilter: false, hasBackdrop: false, None, opaqueCompatible: false)) : None;

    internal Option<SKPaint> Cast(Seq<(Shadow Shadow, SKColorF Color)> stack)
        => Some(stack).Filter(static held => !held.IsEmpty).Map(_ => Casts.GetOrAdd((stack, Space), () => {
            (Seq<(Shadow Shadow, SKColorF Color)> inside, Seq<(Shadow Shadow, SKColorF Color)> outside) = stack.Partition(static held => held.Shadow.Inside);
            Seq<SKImageFilter> graph = outside.Map(held => held.Shadow.Filtered(held.Color, _boundary)).Strict().Add(s_source)
                + inside.Map(held => held.Shadow.Filtered(held.Color, _boundary)).Strict();
            using SKImageFilter merged = SKImageFilter.CreateMerge([.. graph]);
            graph.Filter(static filter => !ReferenceEquals(filter, s_source)).Iter(static filter => filter.Dispose());
            return new SKPaint { ImageFilter = merged };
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

    internal (SKImage Image, SKRect SourceRect, SKSamplingOptions Sampling) PrepareImage(ImageSource origin, SKImage source, SKRect sourceRect, SKSize deviceSize,
        ImageRendering rendering, bool hasScaleShader) {
        float density = sourceRect is { Width: > 0f, Height: > 0f } ? MathF.Min(deviceSize.Width / sourceRect.Width, deviceSize.Height / sourceRect.Height) : 1f;
        bool isGpu = _device is PaintDevice.Graphite or PaintDevice.Ganesh;
        if (isGpu && rendering.PrefersMipmaps(density)) {
            Option<SKImage> mipmapped = Uploads.GetOrAdd((origin.Generation, source.UniqueId, true), () => _device switch {
                PaintDevice.Graphite { Recorder: var recorder } => Optional(source.ToTextureImage(recorder, mipmapped: true)),
                PaintDevice.Ganesh { Context: GRContext context } => Optional(source.ToTextureImage(context, mipmapped: true, budgeted: true)),
                PaintDevice.Ganesh or PaintDevice.Raster => None,
            });
            if (mipmapped.IsSome) {
                SKImage gpu = mipmapped.ValueUnsafe();
                return (gpu, sourceRect, rendering.Sampling(density, hasMipmaps: true, isGpu: true));
            }
        }
        bool fullSource = sourceRect.Left.CompareTo(0f) is 0 && sourceRect.Top.CompareTo(0f) is 0
            && float.Abs(sourceRect.Width - source.Width) < 0.5f && float.Abs(sourceRect.Height - source.Height) < 0.5f;
        if (!isGpu && !hasScaleShader && fullSource && rendering.WantsDownsample(density)) {
            SKSizeI targetPixels = new(int.Clamp((int)MathF.Ceiling(deviceSize.Width), 1, source.Width), int.Clamp((int)MathF.Ceiling(deviceSize.Height), 1, source.Height));
            if (targetPixels.Width < source.Width || targetPixels.Height < source.Height) {
                Option<SKImage> resized = Downsamples.GetOrAdd((origin.Generation, source.UniqueId, targetPixels), () => Downsampled(source, targetPixels));
                if (resized.IsSome) {
                    SKImage small = resized.ValueUnsafe();
                    return (small, SKRect.Create(small.Width, small.Height), new SKSamplingOptions(SKFilterMode.Linear, SKMipmapMode.None));
                }
            }
        }
        return (source, sourceRect, rendering.Sampling(density, hasMipmaps: false, isGpu));
    }

    private static Option<SKImage> Downsampled(SKImage source, SKSizeI targetPixels) {
        SKImageInfo info = source.Info.WithSize(targetPixels);
        using SKBitmap bitmap = new(info);
        if (!source.ScalePixels(bitmap.PeekPixels(), s_mitchell)) return None;
        bitmap.SetImmutable();
        return Optional(SKImage.FromBitmap(bitmap));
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
        => _device switch {
            PaintDevice.Raster => SKSurface.Create(info, _properties),
            PaintDevice.Ganesh { Context: var context } => SKSurface.Create(context, budgeted: true, info, _properties),
            PaintDevice.Graphite { Recorder: var recorder } => SKSurface.Create(recorder, info, _properties),
        };

    // --- [RETENTION]

    internal Task PrefetchAsync(Painting painting, float scale, Action? invalidate = null, CancellationToken cancellation = default) {
        Seq<LayoutNode> drawn = painting.Roots.Bind(static layout => layout.Preorder).Strict();
        Seq<DecodedKey> requests = drawn
            .Choose(layout => layout.View.Case<View.Image>().Bind(image => image.Source is ImageSource.Encoded { Animated: false } encoded
                ? Some(Decoding.Requested(layout, image, encoded, scale))
                : None))
            .Distinct()
            .Strict();
        List<Task> tasks = [];
        foreach (DecodedKey key in requests) {
            if (Decoded.Find(key).IsSome) continue;
            CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(cancellation);
            if (!_inflight.TryAdd(key, linked)) {
                linked.Dispose();
                continue;
            }
            tasks.Add(RunDecodeAsync(key, linked, invalidate));
        }
        return tasks.Count is 0 ? Task.CompletedTask : Task.WhenAll(tasks);

        async Task RunDecodeAsync(DecodedKey key, CancellationTokenSource cts, Action? notify) {
            try {
                Fin<Decoded> result = await Decoding.DecodeCpuAsync(key, cancellation: cts.Token).ConfigureAwait(false);
                if (result.IsSucc && !cts.Token.IsCancellationRequested) {
                    _ = Decoded.TryInsert(key, result.ThrowIfFail());
                    notify?.Invoke();
                }
            } finally {
                if (_inflight.TryRemove(key, out CancellationTokenSource? owned)) owned.Dispose();
            }
        }
    }

    internal Fin<Unit> Retain(Painting painting, float scale) {
        ConfigureHeadroom(painting.Root.Cascade.Theme.Host.Headroom);
        Seq<LayoutNode> roots = painting.Roots;
        return _retained.Exists(held => held.Roots == roots && held.Scale.CompareTo(scale) is 0) ? unit : Retained(painting, roots, scale);
    }

    private Fin<Unit> Retained(Painting painting, Seq<LayoutNode> roots, float scale) {
        Seq<LayoutNode> drawn = roots.Bind(static layout => layout.Preorder).Strict();
        _retained = None;
        (_independentSlots + _deviceSlots).Iter(static slot => slot.Evict());
        Decoding media = _media.GetValue(painting.Shaping, shaping => new Decoding(_target, shaping, info => Optional(Offscreen(info))));
        Seq<((LayoutNode Layout, Icon.Art Source) Shown, Fin<LoadedMedia> Media)> arts = (
            from layout in drawn
            from art in Icons(layout).Choose(static icon => icon switch {
                Icon.Art art => Some(art),
                Icon.Outlined => None,
            }).Distinct()
            let key = Keyed(layout, art)
            select (Shown: (layout, art), Media: Arts.GetOrAdd(key, () => media.Load(key)))).Strict();
        Seq<(LayoutNode Layout, View.Image Image)> images = drawn.Choose(layout => layout.View.Case<View.Image>().Map(image => (layout, image))).Strict();
        Seq<Fin<Decoded>> decoded = images.Choose(held =>
            from encoded in Optional(held.Image.Source as ImageSource.Encoded)
            let key = Decoding.Requested(held.Layout, held.Image, encoded, scale)
            select Decoded.GetOrAdd(key, () => media.Decode(key))).Strict();
        Fin<Seq<SKImage>> opened = toSeq(images.Choose(static held => Optional(held.Image.Source as ImageSource.Backed)).Distinct())
            .Traverse(source => Pictures.GetOrAdd(source,
                static backed => backed.Retain().ToFin(Fault.Of(UIReason.Unreadable, backed.Info)), lease => lease.Open(_device))).As();
        Seq<Fin<Outline>> outlines = drawn.Filter(static layout => layout.Style.Shape is not (Shape.Rounded or Shape.Capsule))
            .Map(layout => Outline.Of(Outlines, layout, SKRect.Create(layout.Frame.Size), 0f)).Strict();
        Seq<Unicolour> series = painting.Root.Cascade.Theme.Series((int)drawn.Choose(static layout => layout.View.Style.Series).Map(static held => held.Ordinal + 1u).Max(0u));
        return (arts.Traverse(static held => held.Media).As(), decoded.Traverse(static held => held).As(), opened, outlines.Traverse(static held => held).As())
            .Apply((loaded, _, _, _) => ignore(_retained = (roots, scale, toHashMap(arts.Map(static held => held.Shown).Zip(loaded)), series))).As();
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

    internal Unit Framed() => _frameSlots.Iter(static slot => slot.Evict());

    internal Option<LoadedMedia> Art(LayoutNode layout, Icon.Art source) => _retained.Bind(held => held.Art.Find((layout, source)));

    internal Option<SKPicture> ArtFrame(LayoutNode layout, Icon.Art source, NodaTime.Duration now)
        => Art(layout, source).Bind(held => {
            if (held is LoadedMedia.Lottie { Motion: var motion }) return Some(MotionFrames.GetOrAdd((motion, now), () => {
                SKRect bounds = SKRect.Create(motion.Size);
                held.Seek(now);
                return Recorded(bounds, canvas => motion.Render(canvas, bounds));
            }));
            _ = held.Seek(now);
            return held.Still;
        });

    internal Option<SKImage> Frame(LayoutNode layout, View.Image image, NodaTime.Duration now)
        => image.Source switch {
            ImageSource.Still { Image: var still } => Some(still),
            ImageSource.Backed backed => Pictures.Find(backed),
            ImageSource.Encoded encoded => from kept in _retained
                                           from frames in Decoded.Find(Decoding.Requested(layout, image, encoded, kept.Scale))
                                           select frames.At(now),
        };

    public void Dispose() {
        foreach (KeyValuePair<DecodedKey, CancellationTokenSource> entry in _inflight) {
            entry.Value.Cancel();
            entry.Value.Dispose();
        }
        _inflight.Clear();
        (_independentSlots + _deviceSlots + _frameSlots).Iter(static slot => slot.Dispose());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Disposables {
    extension<T>(T resource) where T : IDisposable {
        internal TResult Using<TResult>(Func<T, TResult> use) {
            using (resource) return use(resource);
        }
    }
}
