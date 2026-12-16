using System.Runtime.CompilerServices;
using Rasm.UI.Editing;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Typography;
using SkiaSharp;
using Topten.RichTextKit;
using Wacton.Unicolour;

namespace Rasm.UI.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface ISlot : IDisposable {
    public void Evict();
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Slot<TKey, TValue>(Action<TValue> release, Action<TKey>? relinquish = null) : ISlot where TKey : notnull where TValue : notnull {
    private readonly Lock _gate = new();
    private System.Collections.Generic.Dictionary<TKey, (TKey Owner, TValue Value)> _live = [];
    private System.Collections.Generic.Dictionary<TKey, (TKey Owner, TValue Value)> _aging = [];

    internal Seq<TValue> Values {
        get {
            lock (_gate) return toSeq(_live.Values.Concat(_aging.Values)).Map(static held => held.Value).Strict();
        }
    }

    internal Option<TValue> Find(TKey key) {
        lock (_gate) return _live.TryGetValue(key, out var live) ? Some(live.Value)
            : _aging.Remove(key, out var aged) ? Some(Added(aged.Owner, aged.Value)) : None;
    }

    internal TValue GetOrAdd(TKey key, Func<TValue> make) {
        lock (_gate) return Find(key).IfNone(() => Added(key, make()));
    }

    internal Fin<TValue> GetOrAdd(TKey key, Func<Fin<TValue>> make) {
        lock (_gate) return Find(key).Match(Some: Fin.Succ, None: () => make().Map(made => Added(key, made)));
    }

    internal Fin<TValue> GetOrAdd(TKey key, Func<TKey, Fin<TKey>> acquire, Func<TKey, Fin<TValue>> make) {
        lock (_gate) return Find(key).Match(Some: Fin.Succ, None: () => acquire(key).Bind(owner =>
            Try.lift(() => make(owner)).Run().BiMap(
                Succ: value => Added(owner, value),
                Fail: error => { relinquish?.Invoke(owner); return error; })));
    }

    public void Evict() {
        lock (_gate) {
            toSeq(_aging.Values).Iter(pair => {
                try { release(pair.Value); }
                finally { relinquish?.Invoke(pair.Owner); }
            });
            _aging.Clear();
            (_live, _aging) = (_aging, _live);
        }
    }

    public void Dispose() {
        Evict();
        Evict();
    }

    private TValue Added(TKey key, TValue made) {
        _live[key] = (key, made);
        return made;
    }
}

internal sealed class PaintCache : IDisposable {

    // --- [STATE]

    private static readonly SKImageFilter s_source = SKImageFilter.CreateOffset(0f, 0f);
    private static readonly SKColorSpace s_srgb = SKColorSpace.CreateSrgb();
    private readonly PaintDevice _device;
    private readonly SKImageInfo _target;
    private readonly SKSurfaceProperties _properties;
    private readonly ConditionalWeakTable<Shaping, Decoding> _media = [];
    private readonly Seq<ISlot> _sceneSlots;
    private readonly Seq<ISlot> _frameSlots;
    private Option<(Seq<LayoutNode> Roots, float Scale, HashSet<Seq<Key>> Moving, HashMap<(LayoutNode Layout, Icon.Art Source), LoadedMedia> Art, Seq<Unicolour> Series)> _retained;

    internal PaintCache(PaintDevice device, SKImageInfo target, SKSurfaceProperties properties) {
        (_device, _target, _properties) = (device, target, properties);
        Space = target.ColorSpace ?? s_srgb;
        Raster = new TextPaintOptions {
            Edging = properties.PixelGeometry is SKPixelGeometry.Unknown ? SKFontEdging.Antialias : SKFontEdging.SubpixelAntialias,
            Hinting = properties.IsUseDeviceIndependentFonts ? SKFontHinting.None : SKFontHinting.Slight,
            SubpixelPositioning = true,
        };
        Blobs = run => TextBlobs.GetOrAdd(run, () => Blob(run));
        _sceneSlots = [Recordings, Leaves, TextOutlines, TextBlobs, Outlines, Interiors, Contours, Sprites, Levels, Labels, Slopes, Arts, Decoded, Pictures];
        _frameSlots = [Filters, Brushes, Valued, Dots, Stamps, Fields, Glyphs, Shadows, Casts, Strokes, Fades, Opacities, Tints, Solids];
        Precision = target.BytesPerPixel < 8 ? SKCanvasSaveLayerRecFlags.F16ColorType : SKCanvasSaveLayerRecFlags.None;
    }

    internal TextPaintOptions Raster { get; }
    internal SKColorSpace Space { get; }
    internal SKCanvasSaveLayerRecFlags Precision { get; }
    internal Func<Typeset.Run, Option<SKTextBlob>> Blobs { get; }
    internal HashSet<Seq<Key>> Moving => _retained.Map(static held => held.Moving).IfNone([]);
    internal Seq<Unicolour> Series => _retained.Map(static held => held.Series).IfNone([]);

    private Option<SKTextBlob> Blob(Typeset.Run run) {
        using SKFont font = new(run.Typeface, run.FontSize) { Edging = Raster.Edging, Hinting = Raster.Hinting, Subpixel = Raster.SubpixelPositioning };
        using SKTextBlobBuilder builder = new();
        builder.AddPositionedRun(run.Glyphs.Span, font, run.Positions.Span);
        return Optional(builder.Build());
    }

    // --- [SLOTS]

    internal Slot<(LayoutNode Layout, PaintContext Context, float Alpha, HashSet<Seq<Key>> Live), SKDrawable> Recordings { get; } = new(static value => value.Dispose());
    internal Slot<LayoutNode, Leaf> Leaves { get; } = new(static value => value.Dispose());
    internal Slot<Typeset, SKPath> TextOutlines { get; } = new(static value => value.Dispose());
    private Slot<Typeset.Run, Option<SKTextBlob>> TextBlobs { get; } = new(static value => value.Iter(static blob => blob.Dispose()));
    internal Slot<OutlineKey, Outline> Outlines { get; } = new(static value => value.Dispose());
    internal Slot<MarkKey, Outline.Traced> Interiors { get; } = new(static value => value.Dispose());
    internal Slot<MarkKey, Outline.Traced> Contours { get; } = new(static value => value.Dispose());
    internal Slot<(LayoutNode Layout, Option<Marker> Marker, float Diameter, float Scale), Option<SKImage>> Sprites { get; } = new(static value => value.Iter(static image => image.Dispose()));
    internal Slot<MarkKey, Seq<(int Step, Outline.Traced Cells)>> Levels { get; } = new(static value => value.Iter(static level => level.Cells.Dispose()));
    internal Slot<(Typeset Set, MarkKey Mark, float Offset), Option<SKTextBlob>> Labels { get; } = new(static value => value.Iter(static blob => blob.Dispose()));
    internal Slot<(Outline Shape, float Scale), Option<Material.Image>> Slopes { get; } = new(static value => value.Iter(static map => map.Source.Dispose()));
    internal Slot<FillKey, Option<SKImageFilter>> Filters { get; } = new(static value => value.Iter(static filter => filter.Dispose()));
    internal Slot<FillKey, Option<SKPaint>> Brushes { get; } = new(static value => value.Iter(static paint => paint.Dispose()));
    internal Slot<(LayoutNode Layout, SKImage Source, SKRect Target, SKSamplingOptions Sampling), Option<SKPaint>> Valued { get; } = new(static value => value.Iter(static paint => paint.Dispose()));
    internal Slot<(MarkKey Mark, Seq<SKPaint> Paints), SKPicture> Dots { get; } = new(static value => value.Dispose());
    internal Slot<(LayoutNode Layout, MarkKey Mark, Option<Marker> Marker, SKColorF Color), Option<SKPicture>> Stamps { get; } = new(static value => value.Iter(static picture => picture.Dispose()));
    internal Slot<(LayoutNode Layout, MarkKey Mark, Option<SKColorF> Lead), Option<SKPicture>> Fields { get; } = new(static value => value.Iter(static picture => picture.Dispose()));
    private Slot<(OutlineKey Key, SKColorF Color), SKPicture> Glyphs { get; } = new(static value => value.Dispose());
    private Slot<ArtKey, LoadedMedia> Arts { get; } = new(static value => value.Dispose());
    private Slot<ImageSource.Backed, SKImage> Pictures { get; } = new(static image => image.Dispose(), static owner => owner.Dispose());
    private Slot<(ImageSource.Encoded Source, SKSizeI Pixels), Decoded> Decoded { get; } = new(static value => value.Dispose());
    private Slot<(Shadow Shadow, SKColorF Color), SKPaint> Shadows { get; } = new(static value => value.Dispose());
    private Slot<Seq<(Shadow Shadow, SKColorF Color)>, SKPaint> Casts { get; } = new(static value => value.Dispose());
    private Slot<(Stroke Stroke, SKColorF Color, float Width, uint Ordinal, float Clock, Option<SKBlender> Blend), SKPaint> Strokes { get; } = new(static value => value.Dispose());
    private Slot<(SKPoint From, SKPoint To, float Start, float End), SKPaint> Fades { get; } = new(static value => value.Dispose());
    private Slot<(float Alpha, Option<SKImageFilter> Filter), SKPaint> Opacities { get; } = new(static value => value.Dispose());
    private Slot<(Option<SKPicture> Still, SKColorF Tint), SKPaint> Tints { get; } = new(static value => value.Dispose());
    private Slot<(SKColorF Color, Option<SKBlender> Blend), SKPaint> Solids { get; } = new(static value => value.Dispose());

    // --- [LAYERS]

    internal Option<SKPaint> Opacity(float alpha, Option<SKImageFilter> filter)
        => alpha < 1f || filter.IsSome ? Some(Opacities.GetOrAdd((alpha, filter), () => new SKPaint { ColorF = new SKColorF(0f, 0f, 0f, alpha), ImageFilter = filter.Match<SKImageFilter?>(static value => value, static () => null) })) : None;

    internal Option<SKCanvasSaveLayerRec> Isolation(Painting painting) => painting.Blends ? Some(new SKCanvasSaveLayerRec { Flags = Precision }) : None;

    internal Option<SKPaint> Cast(Seq<(Shadow Shadow, SKColorF Color)> stack)
        => Some(stack).Filter(static held => !held.IsEmpty).Map(_ => Casts.GetOrAdd(stack, () => {
            Seq<SKImageFilter> graph = stack.Filter(static held => !held.Shadow.Inside).Map(static held => held.Shadow.Filtered(held.Color)).Strict().Add(s_source)
                + stack.Filter(static held => held.Shadow.Inside).Map(static held => held.Shadow.Filtered(held.Color)).Strict();
            using SKImageFilter merged = SKImageFilter.CreateMerge([.. graph]);
            graph.Filter(static filter => !ReferenceEquals(filter, s_source)).Iter(static filter => filter.Dispose());
            return new SKPaint { ImageFilter = merged };
        }));

    internal SKPaint Shadowed((Shadow Shadow, SKColorF Color) held)
        => Shadows.GetOrAdd(held, () => {
            using SKMaskFilter? blur = held.Shadow.Blur > 0f ? SKMaskFilter.CreateBlur(SKBlurStyle.Normal, held.Shadow.Blur) : null;
            return new SKPaint { IsAntialias = true, ColorF = held.Color, MaskFilter = blur };
        });

    internal SKCanvasSaveLayerRecFlags Layer(Option<SKBlender> blend)
        => Precision | blend.Map(static _ => SKCanvasSaveLayerRecFlags.InitializeWithPrevious).IfNone(SKCanvasSaveLayerRecFlags.None);

    // --- [PAINTS]

    internal SKPaint Stroke(Stroke stroke, SKColorF color, float width, uint ordinal, float clock, Option<SKBlender> blend)
        => Strokes.GetOrAdd((stroke, color, width, ordinal, stroke.Timed ? clock : 0f, blend), () => {
            using SKPathEffect? effect = (stroke.Patterns.IsEmpty ? [] : stroke.Patterns[(int)(ordinal % (uint)stroke.Patterns.Count)])
                .Choose(pattern => Optional(pattern.Effect(width, clock)))
                .Fold(Option<SKPathEffect>.None, static (inner, outer) => Some(inner.Map(held => held.Using(under => outer.Using(over => SKPathEffect.CreateCompose(over, under)))).IfNone(outer))).Match<SKPathEffect?>(static value => value, static () => null);
            return new SKPaint {
                IsAntialias = true, ColorF = color, Style = SKPaintStyle.Stroke, StrokeWidth = width, StrokeCap = stroke.Cap, StrokeJoin = stroke.Join, PathEffect = effect, Blender = blend.Match<SKBlender?>(static value => value, static () => null),
            };
        });

    internal SKPaint FadeMask((SKPoint From, SKPoint To, float Start, float End) fade)
        => Fades.GetOrAdd(fade, () => SKShader.CreateLinearGradient(fade.From, fade.To, [SKColors.Transparent, SKColors.Black, SKColors.Black, SKColors.Transparent],
            [0f, fade.Start, 1f - fade.End, 1f], SKShaderTileMode.Clamp).Using(static shader => new SKPaint { Shader = shader, BlendMode = SKBlendMode.DstIn }));

    internal Option<SKPaint> Tint(LoadedMedia art, Icon.Art source, Func<Option<SKColorF>> color)
        => source.Tinted
            ? color().Map(tint => Tints.GetOrAdd((art.Still, tint), () => {
                using SKColorFilter washed = tint.Tinting();
                using SKShader? shader = art.Still.Map(static picture => picture.ToShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, SKFilterMode.Linear, SKMatrix.Identity, picture.CullRect)).Match<SKShader?>(static value => value, static () => null);
                return new SKPaint { IsAntialias = true, ColorFilter = washed, Shader = shader };
            }))
            : None;

    internal SKPaint Solid(SKColorF color, Option<SKBlender> blend)
        => Solids.GetOrAdd((color, blend), () => new SKPaint { IsAntialias = true, ColorF = color, Blender = blend.Match<SKBlender?>(static value => value, static () => null) });

    internal Option<SKPicture> Glyph(OutlineKey key, SKColorF color)
        => Outline.Keyed(Outlines, key).ToOption().Map(outline => Glyphs.GetOrAdd((key, color), () => Recorded(key.Frame, canvas => outline.Draw(canvas, Solid(color, None)))));

    // --- [OFFSCREENS]

    internal static SKPicture Recorded(SKRect cull, Action<SKCanvas> draw) {
        using SKPictureRecorder recorder = new();
        draw(recorder.BeginRecording(cull));
        return recorder.EndRecording();
    }

    internal Option<SKImage> Rasterized(SKSize size, float scale, SKColorType type, Action<SKCanvas> draw) {
        SKSizeI pixels = Capture.Pixels(size, scale);
        using SKSurface? surface = Offscreen(new SKImageInfo(int.Max(1, pixels.Width), int.Max(1, pixels.Height), type, SKAlphaType.Premul, Space));
        return Optional(surface).Map(held => {
            held.Canvas.Scale(scale);
            draw(held.Canvas);
            return held.Snapshot();
        });
    }

    internal Option<SKShader> Rastered(SKShader drawn, SKRect frame, float scale) {
        using SKShader owned = drawn;
        using SKPaint paint = new() { Shader = owned };
        return Rasterized(frame.Size, scale, _target.ColorType, canvas => canvas.DrawRect(SKRect.Create(frame.Size), paint)).Map(image => image.Using(held =>
            held.ToShader(SKShaderTileMode.Clamp, SKShaderTileMode.Clamp, new SKSamplingOptions(SKFilterMode.Linear), SKMatrix.CreateScaleTranslation(1f / scale, 1f / scale, frame.Left, frame.Top))));
    }

    private SKSurface? Offscreen(SKImageInfo info)
        => _device switch {
            PaintDevice.Raster => SKSurface.Create(info, _properties),
            PaintDevice.Ganesh { Context: var context } => SKSurface.Create(context, budgeted: true, info, _properties),
            PaintDevice.Graphite { Recorder: var recorder } => SKSurface.Create(recorder, info, _properties),
        };

    // --- [RETENTION]

    internal Fin<Unit> Retain(Painting painting, float scale) {
        Seq<LayoutNode> roots = painting.Roots;
        return _retained.Exists(held => held.Roots == roots && held.Scale.CompareTo(scale) == 0) ? unit : Retained(painting, roots, scale);
    }

    private Fin<Unit> Retained(Painting painting, Seq<LayoutNode> roots, float scale) {
        Seq<LayoutNode> drawn = roots.Bind(static layout => layout.Preorder).Strict();
        drawn.Iter(layout => Leaves.Find(layout));
        drawn.Choose(static layout => layout.TextNode).Bind(static text => text.Typeset.Lines).Bind(static line => line.Runs).Iter(held => TextBlobs.Find(held.Run));
        _retained = None;
        _sceneSlots.Iter(static slot => slot.Evict());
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
        Seq<(Seq<Key> Path, Fin<Decoded> Frames)> decoded = images.Choose(held =>
            from encoded in Optional(held.Image.Source as ImageSource.Encoded)
            let key = Decoding.Requested(held.Layout, held.Image, encoded, scale)
            select (held.Layout.Path, Decoded.GetOrAdd(key, () => media.Decode(key)))).Strict();
        Fin<Seq<SKImage>> opened = toSeq(images.Choose(static held => Optional(held.Image.Source as ImageSource.Backed)).Distinct())
            .Traverse(source => Pictures.GetOrAdd(source,
                static backed => backed.Retain().ToFin(Fault.Of(UIReason.Unreadable, backed.Info)), lease => lease.Open(_device))).As();
        Seq<Fin<Outline>> outlines = drawn.Filter(static layout => layout.Style.Shape is not (Shape.Rounded or Shape.Capsule))
            .Map(layout => Outline.Of(Outlines, layout, SKRect.Create(layout.Frame.Size), 0f)).Strict();
        Seq<Unicolour> series = painting.Root.Cascade.Theme.Series((int)drawn.Choose(static layout => layout.View.Style.Series).Map(static held => held.Ordinal + 1u).Max(0u));
        return (arts.Traverse(static held => held.Media).As(), decoded.Traverse(static held => held.Frames).As(), opened, outlines.Traverse(static held => held).As()).Apply((loaded, _, _, _) =>
            Held(roots, scale, drawn, toHashMap(arts.Map(static held => held.Shown).Zip(loaded)),
                decoded.Filter(static held => held.Frames.Exists(static frames => frames.Animated)).Map(static held => held.Path), series)).As();
    }

    private Unit Held(Seq<LayoutNode> roots, float scale, Seq<LayoutNode> drawn, HashMap<(LayoutNode Layout, Icon.Art Source), LoadedMedia> art, Seq<Seq<Key>> played,
        Seq<Unicolour> series) {
        _retained = (roots, scale, toHashSet(drawn.Filter(static layout => layout.Timed || layout.Style.Inputs.Pointing).Map(static layout => layout.Path)
            + toSeq(art.AsIterable()).Filter(static shown => shown.Value.Animated).Map(static shown => shown.Key.Layout.Path) + played), art, series);
        return unit;
    }

    private static Seq<Icon> Icons(LayoutNode layout)
        => layout.View.Case<View.Glyph>().Map(static glyph => glyph.Icon).ToSeq() + layout.Style.Inputs.Arts + layout.View.Traced.ToSeq().Bind(static figure => figure.Art).Map(static marker => marker.Icon);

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

    internal Unit Framed(PaintPass pass) {
        _frameSlots.Iter(static slot => slot.Evict());
        _retained.Iter(held => toSeq(held.Art.Values).Filter(static shown => shown.Animated).Distinct().Iter(shown => shown.Seek(pass.Painting.Now)));
        return Leaves.Values.Iter(leaf => leaf.Drawn.Swap(held => held with { Pass = pass }));
    }

    internal Option<LoadedMedia> Art(LayoutNode layout, Icon.Art source) => _retained.Bind(held => held.Art.Find((layout, source)));

    internal Option<SKImage> Frame(LayoutNode layout, View.Image image, NodaTime.Duration now)
        => image.Source switch {
            ImageSource.Still { Image: var still } => Some(still),
            ImageSource.Backed backed => Pictures.Find(backed),
            ImageSource.Encoded encoded => from kept in _retained
                                           from frames in Decoded.Find(Decoding.Requested(layout, image, encoded, kept.Scale))
                                           select frames.At(now),
        };

    public void Dispose() => (_sceneSlots + _frameSlots).Iter(static slot => slot.Dispose());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Disposables {
    extension<T>(T resource) where T : IDisposable {
        internal TResult Using<TResult>(Func<T, TResult> use) {
            using (resource) return use(resource);
        }
    }
}
