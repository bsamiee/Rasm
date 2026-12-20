using System.Numerics;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Input;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;

namespace Rasm.Presentation.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Painting {
    internal Painting(LayoutNode root, Shaping shaping, NodaTime.Duration now) => (Root, Shaping, Now) = (root, shaping, now);

    public SKRect Bounds => Root.SubtreeBounds;

    public Option<Seq<SKRect>> Placed(params Seq<Key> nodes) {
        Seq<LayoutNode> laid = Root.Preorder.Strict();
        Placements places = PlacementIndex.IfNone(() => new Placements(toHashMap(laid.Map(static held => (held.Path, held))), [], SKRect.Create(Root.Frame.Size)));
        return nodes.Traverse(node => laid.Find(held => node.Ends(held.Path)).Bind(held => places.Frame(held.Path))).As();
    }

    public bool Extended
        => (Root.Cascade.Theme.Theme.Palette.Gamut.Rgb is var gamut
                && (gamut.ChromaticityR, gamut.ChromaticityG, gamut.ChromaticityB, gamut.WhitePoint)
                    != (RgbConfiguration.StandardRgb.ChromaticityR, RgbConfiguration.StandardRgb.ChromaticityG, RgbConfiguration.StandardRgb.ChromaticityB,
                        RgbConfiguration.StandardRgb.WhitePoint))
            || Roots.Exists(static root => !root.Bearing(NodeTrait.Extended).IsEmpty)
            || (Root.Cascade.Theme.Host.Headroom > 1f && Roots.Exists(static root =>
                root.Preorder.Exists(static node => node.View.Style.Role.IsSome && node.Style.Inputs.RequestsHeadroom)));

    public ResourceLease Retain() {
        ResourceLease lease = new();
        PinResources(lease);
        return lease;
    }

    internal void PinResources(ResourceLease lease)
        => Roots.Bind(static root => root.Preorder).Choose(static node => node.View.Case<View.Image>().Map(static image => image.Source))
            .Distinct().Choose(static source => source.RetainSource()).Iter(lease.Pin);

    internal Configuration Gamut => Root.Cascade.Theme.Theme.Palette.Gamut;

    internal bool Blends => Roots.Exists(static root => !root.Bearing(NodeTrait.Blended).IsEmpty);

    internal Seq<LayoutNode> Roots => (Root.Cons(Leaving.Map(static left => left.Last)) + Overlays.Values.ToSeq().Map(static held => held.Overlay)).Strict();

    internal LayoutNode Root { get; }
    internal Shaping Shaping { get; }
    internal NodaTime.Duration Now { get; }
    internal Option<Placements> PlacementIndex { get; init; }
    internal HashMap<Seq<Key>, SKPoint> Shifts { get; init; }
    internal HashMap<Seq<Key>, Scroller> Scrollers { get; init; }
    internal HashMap<Seq<Key>, Tweened> Tweens { get; init; }
    internal Seq<Departure> Leaving { get; init; }
    internal HashMap<Seq<Key>, (PlacedNode Plot, LayoutNode Overlay)> Overlays { get; init; }
    internal HashMap<Seq<Key>, HashMap<StyleState, float>> Tones { get; init; }
    internal Option<(PlacedNode Node, float Weight)> Ring { get; init; }
    internal Option<(Seq<Key> Path, SKPoint At)> Pointer { get; init; }
    internal HashSet<Seq<Key>> Backed { get; init; }
    internal Option<TextSession> Entering { get; init; }
}

internal sealed record Tweened {
    internal SKPoint Shift { get; init; }
    internal Option<SKSize> Clip { get; init; }
    internal Option<float> Opacity { get; init; }
    internal Option<Matrix4x4> Transform { get; init; }
    internal Option<PlotPlane> Plane { get; init; }
    internal Option<Figure> Figure { get; init; }
}

internal sealed record Departure(LayoutNode Last, NodePlace Place, SKPoint At, float Opacity);

public closed record PaintDevice {
    public sealed record Raster : PaintDevice;

    public sealed record Ganesh(GRRecordingContext Context) : PaintDevice;

    public sealed record Graphite(SKGraphiteRecorder Recorder) : PaintDevice;
}

internal static class Layering {
    internal static int Enter(SKCanvas canvas, SKRect hint, SKPaint? paint, SKCanvasSaveLayerRecFlags flags)
        => flags switch {
            SKCanvasSaveLayerRecFlags.None when Finite(hint) => canvas.SaveLayer(hint, paint),
            SKCanvasSaveLayerRecFlags.None => canvas.SaveLayer(paint),
            _ => Recorded(canvas, paint, flags),
        };

    private static int Recorded(SKCanvas canvas, SKPaint? paint, SKCanvasSaveLayerRecFlags flags) {
        SKCanvasSaveLayerRec record = new() { Paint = paint, Flags = flags };
        int depth = canvas.SaveLayer(in record);
        GC.KeepAlive(paint);
        return depth;
    }

    internal static bool Finite(SKRect rect)
        => float.IsFinite(rect.Left) && float.IsFinite(rect.Top) && float.IsFinite(rect.Right) && float.IsFinite(rect.Bottom);
}

internal sealed record PaintContext(SKMatrix Device) {

    // --- [PLACEMENT]

    internal HashMap<StyleState, float> Tones { get; init; }
    internal Option<PlotFrame> Plot { get; init; }
    internal Seq<Unicolour> Series { get; init; }

    internal float Scale => Device.MapRadius(1f);

    internal SKPoint Snapped(SKPoint shift)
        => Device switch {
            { SkewX: 0f, SkewY: 0f, Persp0: 0f, Persp1: 0f, ScaleX: not 0f, ScaleY: not 0f }
                => new SKPoint(MathF.Round(shift.X * Device.ScaleX, MidpointRounding.ToEven) / Device.ScaleX, MathF.Round(shift.Y * Device.ScaleY,
                    MidpointRounding.ToEven) / Device.ScaleY),
            _ => shift,
        };

    internal PaintContext Translated(SKPoint at)
        => this with { Device = Device.PreConcat(SKMatrix.CreateTranslation(at.X, at.Y)), Plot = Plot.Map(plot => plot.Translated(new SKPoint(-at.X, -at.Y))) };

    internal Pen Pen(RoleStyle style) => new(style[StyleLength.Stroke], style[StyleLength.Spacing]) { Device = Device, Icon = style[StyleLength.Icon] };

    // --- [COLORS]

    internal Option<SKColorF> Color(ColorValue value, LayoutNode layout)
        => Tones switch {
            { IsEmpty: true } => Painted(layout, layout.Style, value),
            var tones => tones.AsIterable().ToSeq().Map(tone => (Style: Toned(layout, tone.Key), Weight: tone.Value))
                .Add((layout.Style, Weight: float.Max(0f, 1f - tones.Values.Sum(static tone => tone))))
                .Filter(static held => held.Weight > 0f)
                .Traverse(held => Painted(layout, held.Style, value).Map(color => (Color: color.ToUnicolour(), held.Weight))).As()
                .Bind(static colors => colors.Head.Map(first => colors.Tail.Fold(first, static (sum, next) =>
                    (sum.Color.Mix(next.Color, ColourSpace.Oklab, next.Weight / (sum.Weight + next.Weight)), sum.Weight + next.Weight)).Color.ToSKColorF())),
        };

    internal Option<SKColorF> Lead(LayoutNode layout) => (layout.Style.Strokes.Head.Map(static stroke => stroke.Color) || layout.Style.Solid).Bind(value => Color(value, layout));

    private static RoleStyle Toned(LayoutNode layout, StyleState tone) => layout.Cascade.Resolve(layout.Style.Role, layout.Style.Phase.Marks.TryAdd(tone));

    private Option<SKColorF> Painted(LayoutNode layout, RoleStyle style, ColorValue value)
        => style.Color(layout.View.Style.Series.IsSome ? Seried(value, layout, style) : value);

    private ColorValue Seried(ColorValue value, LayoutNode layout, RoleStyle style)
        => value switch {
            ColorValue.Data data => layout.View.Style.Series.Bind(series => series.Color
                || series.Value.Bind(at => style.Cascaded.Scale.Bind(ramp => ramp.Valued(at)))
                || style.Cascaded.Palette.Bind(palette => palette.Count switch {
                    0 => None,
                    var count => palette.At((int)(series.Ordinal % (uint)count)),
                })
                || Series.At((int)series.Ordinal).Map(static color => (ColorValue)new ColorValue.Fixed(color))).IfNone(data),
            ColorValue.Mixed mixed => mixed with { From = Seried(mixed.From, layout, style), To = Seried(mixed.To, layout, style) },
            ColorValue.Contrasting contrasting => contrasting with {
                Over = Seried(contrasting.Over, layout, style),
                Candidates = contrasting.Candidates.Map(held => Seried(held, layout, style)),
            },
            ColorValue.Relative relative => relative with { From = Seried(relative.From, layout, style) },
            ColorValue.Fixed or ColorValue.Ground or ColorValue.Ink or ColorValue.Fill or ColorValue.Hue or ColorValue.Current => value,
        };
}

internal sealed record PaintPass(PaintCache Cache, Painting Painting, PaintAssets Assets) {
    internal Option<(Option<SKImage> Image, SKRect Frame, SKMatrix Device)> Backdrop { get; init; }
    internal Option<SKMatrix> RecordingDevice { get; init; }

    internal HashSet<Seq<Key>> Moving { get; } = toHashSet((Painting.Tweens.Keys.ToSeq() + Painting.Shifts.Keys.ToSeq())
        .Bind(static path => toSeq(Enumerable.Range(1, path.Count).Select(path.Take))));

    internal SKMatrix DeviceOf(SKCanvas canvas)
        => RecordingDevice.Fold(canvas.TotalMatrix, static (local, device) => device.PreConcat(local));

    internal NodaTime.Duration Time(LayoutNode layout) => layout.Style.Motion == MotionLevel.Full ? Painting.Now : NodaTime.Duration.Zero;

    internal PaintContext Context(SKMatrix device) => new(device) { Series = Assets.Series };

    internal Option<LoadedMedia> Art(LayoutNode layout, Icon.Art icon) => Assets.Art.Find((layout, icon));

    internal Option<SKPoint> PointerAt(LayoutNode layout) => Painting.Pointer.Filter(held => held.Path == layout.Path).Map(static held => held.At);

    internal Option<Outline> Outlined(LayoutNode layout, SKRect frame, float offset) => Outline.Of(Cache.Outlines, layout, frame, offset).ToOption();
}

internal sealed record FillKey(LayoutNode Layout, int Index, HashMap<StyleState, float> Tones, SKRect Frame, float Headroom, float Clock, Option<SKPoint> Pointer);

internal sealed record FillContext(PaintPass Pass, LayoutNode Layout, PaintContext Context, SKRect Frame, int Index) {
    internal Option<SKColorF> Color(ColorValue value) => Context.Color(value, Layout);

    internal FillKey Key(PaintInputs inputs)
        => new(Layout, Index, Context.Tones, Frame, Pass.Cache.Boundary.Headroom,
            inputs.Timed || inputs.Arts.Exists(icon => icon switch {
                Icon.Art art => Pass.Art(Layout, art).Exists(static media => media.Animated),
                Icon.Outlined => false,
            }) ? (float)Pass.Time(Layout).TotalSeconds : 0f,
            inputs.Pointing ? Pass.PointerAt(Layout) : None);

    internal PaintTarget Target
        => new(Frame, Color, length => Layout.Style[length], icon => icon switch {
            Icon.Art art => Pass.Art(Layout, art).Bind(media => Pass.Cache.ArtFrame(media, Pass.Time(Layout))),
            Icon.Outlined { Shape: var shape } => Color(Layout.Style.Text).Bind(color => Pass.Cache.Glyph(OutlineKey.Glyph(shape, Layout, shape.Set.Box), color)),
        }) {
            Corners = Layout.Corners,
            Clock = (float)Pass.Time(Layout).TotalSeconds,
            Pointer = Pass.PointerAt(Layout),
            Boundary = Pass.Cache.Boundary,
        };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Painter(PaintDevice device, SKImageInfo target, SKSurfaceProperties properties) : IDisposable {

    // --- [STATE]

    private const int StaticSubtreeThreshold = 8;
    private static readonly SKPaint s_clearPaint = new() { IsAntialias = true, BlendMode = SKBlendMode.Clear };
    private static readonly ColorValue s_ground = new ColorValue.Ground();
    private static readonly ColorValue s_mark = new ColorValue.Ink(Ink.Mark);

    private readonly PaintCache _cache = new(device, target, properties);
    private readonly Lock _drawGate = new();

    public IO<Unit> Draw(SKCanvas canvas, Painting painting, Seq<SKRect> damage) => Draw(canvas, painting, damage, None);

    public IO<Unit> Draw(SKCanvas canvas, Painting painting, Seq<SKRect> damage, Option<(SKImage Image, SKRect Frame)> backdrop, bool nativeBackdrop = false)
        => DrawRetained(canvas, painting, damage, backdrop, nativeBackdrop).Map(static lease => lease.Using(static _ => unit));

    public IO<ResourceLease> DrawRetained(SKCanvas canvas, Painting painting, Seq<SKRect> damage, Option<(SKImage Image, SKRect Frame)> backdrop = default, bool nativeBackdrop = false)
        => IO.lift(() => Retaining(() => Damaged(canvas, painting, damage, backdrop.Match(
            Some: static held => Some((Image: Some(held.Image), held.Frame)),
            None: () => nativeBackdrop ? None : Some((Image: Option<SKImage>.None, Frame: painting.Bounds))))));

    public IO<Unit> Composite(SKCanvas canvas, Painting painting, float opacity, bool nativeBackdrop)
        => CompositeRetained(canvas, painting, opacity, nativeBackdrop).Map(static lease => lease.Using(static _ => unit));

    public IO<ResourceLease> CompositeRetained(SKCanvas canvas, Painting painting, float opacity, bool nativeBackdrop)
        => IO.lift(() => Retaining(() => float.Clamp(opacity, 0f, 1f) switch {
            > 0f and var alpha => CompositePane(canvas, painting, alpha, nativeBackdrop),
            _ => unit,
        }));

    private Fin<Unit> CompositePane(SKCanvas canvas, Painting painting, float alpha, bool nativeBackdrop) {
        using SKAutoCanvasRestore restored = new(canvas);
        _cache.ConfigureHeadroom(painting.Root.Cascade.Theme.Host.Headroom);
        _cache.Group(canvas, painting.Bounds, alpha, isolate: painting.Blends);
        return Painted(canvas, _cache, painting, nativeBackdrop ? None : Some((Option<SKImage>.None, painting.Bounds)));
    }

    private Fin<ResourceLease> Retaining(Func<Fin<Unit>> draw) {
        lock (_drawGate) {
            _cache.RequireLive();
            ResourceLease lease = new();
            using IDisposable binding = lease.Scope();
            return Try.lift(draw).Run().BiMap(Succ: _ => lease, Fail: error => lease.Using(_ => error));
        }
    }

    public IO<Unit> Prefetch(Painting painting, float scale, Option<Action> invalidate = default)
        => IO.liftAsync(async env => {
            await _cache.PrefetchAsync(painting, scale, invalidate.ValueUnsafe(), env.Token).ConfigureAwait(false);
            return unit;
        });

    public void Dispose() {
        lock (_drawGate)
            _cache.Dispose();
    }

    // --- [PANES]

    internal static Fin<Unit> Painted(SKCanvas canvas, PaintCache cache, Painting painting, Option<(Option<SKImage> Image, SKRect Frame)> backdrop = default)
        => cache.Retain(painting, canvas.TotalMatrix.MapRadius(1f))
            .Map(assets => Drawn(canvas, new PaintPass(cache, painting, assets) { Backdrop = backdrop.Map(held => (held.Image, held.Frame, canvas.TotalMatrix)) }));

    private Fin<Unit> Damaged(SKCanvas canvas, Painting painting, Seq<SKRect> damage, Option<(Option<SKImage> Image, SKRect Frame)> backdrop) {
        using SKAutoCanvasRestore restore = new(canvas);
        _ = damage.IsEmpty ? unit : Clipped(canvas, canvas.TotalMatrix, damage);
        canvas.Clear(SKColors.Transparent);
        return Painted(canvas, _cache, painting, backdrop);
    }

    private static Unit Clipped(SKCanvas canvas, SKMatrix device, Seq<SKRect> damage) {
        using SKRegion region = new();
        SKRectI clip = canvas.DeviceClipBounds;
        SKRect limit = new(clip.Left, clip.Top, clip.Right, clip.Bottom);
        region.SetRects([.. damage.Filter(static rect => !rect.IsEmpty && Layering.Finite(rect)).Map(device.MapRect)
            .Map(rect => Layering.Finite(rect)
                ? SKRectI.Ceiling(SKRect.Intersect(rect, limit), outwards: true)
                : clip)]);
        canvas.ClipRegion(region, SKClipOperation.Intersect);
        return unit;
    }

    private static Unit Drawn(SKCanvas canvas, PaintPass pass) {
        Grounded(canvas, pass, pass.Painting.Root);
        DrawNode(canvas, pass, pass.Painting.Root, pass.Context(canvas.TotalMatrix), SKPoint.Empty);
        pass.Painting.Overlays.Values.ToSeq().Iter(held => Overlaid(canvas, pass, held.Plot, held.Overlay));
        pass.Painting.Leaving.Iter(left => Placed(canvas, left.Place, left.Place.Clip, () => {
            canvas.Translate(left.At);
            return DrawLive(canvas, pass, left.Last, (pass.Context(canvas.TotalMatrix) with { Plot = left.Place.Plot }).Translated(left.At),
                new Tweened { Opacity = left.Opacity });
        }));
        return pass.Painting.Ring.Iter(ring => FocusRing(canvas, pass, ring.Node, ring.Weight));
    }

    private static Unit Grounded(SKCanvas canvas, PaintPass pass, LayoutNode root)
        => (from tint in root.Style.Color(s_ground)
            where !root.HasBackground && (root.View.Style.Role.IsNone || root.Style.Cascaded.Fills.IsNone)
            from shape in pass.Outlined(root, root.Frame, 0f)
            select (Shape: shape, Tint: tint)).Iter(held => held.Shape.Draw(canvas, pass.Cache.Solid(held.Tint, None)));

    private static Unit Placed(SKCanvas canvas, NodePlace place, SKRect clip, Func<Unit> draw) {
        using SKAutoCanvasRestore restore = new(canvas);
        canvas.Concat(place.Transform);
        canvas.ClipRect(clip, antialias: true);
        return draw();
    }

    private static Unit Overlaid(SKCanvas canvas, PaintPass pass, PlacedNode plot, LayoutNode overlay)
        => Placed(canvas, plot.Place, plot.Layout.View.Clips(overlay.View) ? SKRect.Intersect(plot.Place.Clip, plot.Frame) : plot.Place.Clip,
            () => DrawNode(canvas, pass, overlay, pass.Context(canvas.TotalMatrix) with { Plot = plot.Place.Plotted(plot.Layout) },
                plot.Frame.Location + pass.Painting.Shifts.Find(overlay.Path).IfNone(SKPoint.Empty)));

    // --- [NODES]

    private static Unit DrawNode(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, SKPoint origin) {
        SKPoint at = origin + layout.Frame.Location;
        using SKAutoCanvasRestore placed = new(canvas);
        canvas.Translate(at);
        return DrawLive(canvas, pass, layout, context.Translated(at), pass.Painting.Tweens.Find(layout.Path));
    }

    private static Unit DrawLive(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, Option<Tweened> tween) {
        tween.Iter(held => canvas.Translate(held.Shift));
        tween.Bind(static held => held.Clip).Iter(size => canvas.ClipRect(SKRect.Create(size), antialias: true));
        Turn(layout, tween).Iter(turn => canvas.Concat(in turn));
        float alpha = tween.Bind(static held => held.Opacity).IfNone(layout.Alpha);
        bool canCull = !pass.Moving.Contains(layout.Path) && layout.View is not (View.Mark or View.Plotted) && layout.Bearing(NodeTrait.Hosting).IsEmpty;
        return (alpha > 0f, canCull, pass.RecordingDevice.IsSome) switch {
            (false, _, _) => unit,
            (true, true, _) when canvas.QuickReject(layout.LocalSubtreeBounds) => unit,
            (true, _, false) when tween.IsNone && context.Tones.IsEmpty && context.Plot.IsNone && IsStaticSubtree(pass, layout)
                => Cached(canvas, pass, layout, context, alpha),
            _ => DrawSelf(canvas, pass, layout, PaintedContext(canvas, pass, layout, context), alpha),
        };
    }

    private static PaintContext PaintedContext(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context)
        => context with {
            Device = pass.DeviceOf(canvas),
            Tones = pass.Painting.Tones.Find(layout.Path).Filter(static own => !own.IsEmpty).IfNone(() => layout.View.Style.Role.IsNone ? context.Tones : []),
        };

    private static Unit Cached(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, float alpha) {
        PaintContext positioned = PaintedContext(canvas, pass, layout, context);
        SubtreePictureKey key = new(layout, pass.Cache.Boundary.Headroom, positioned.Device);
        SKPicture picture = pass.Cache.SubtreePictures.GetOrAdd(key, () => PaintCache.Recorded(
            layout.LocalSubtreeBounds,
            recorded => DrawSelf(recorded, pass with { RecordingDevice = positioned.Device }, layout, positioned, alpha),
            useRTree: true));
        canvas.DrawPicture(picture);
        return unit;
    }

    private static bool IsStaticSubtree(PaintPass pass, LayoutNode root)
        => !root.Children.IsEmpty && root.Preorder.Take(StaticSubtreeThreshold).Count == StaticSubtreeThreshold
            && root.Preorder.ForAll(node => node.View is not (View.Native or View.Image or View.Mark or View.Plotted)
                && !node.View.Animated && node.Style.Backdrop.IsNone && node.Style.Cascaded.Blend.IsNone
                && !node.Style.Inputs.Timed && !node.Style.Inputs.Pointing
                && node.Style.Inputs.Arts.ForAll(icon => icon is not Icon.Art art || !pass.Art(node, art).Exists(static media => media.Animated))
                && (node.View is not View.Glyph { Icon: Icon.Art glyph } || !pass.Art(node, glyph).Exists(static media => media.Animated))
                && !pass.Painting.Tweens.ContainsKey(node.Path) && !pass.Painting.Tones.ContainsKey(node.Path)
                && !pass.Painting.Shifts.ContainsKey(node.Path) && !pass.Painting.Scrollers.ContainsKey(node.Path)
                && !pass.Painting.Backed.Contains(node.Path) && !pass.Painting.Overlays.ContainsKey(node.Path)
                && pass.Painting.Entering.ForAll(session => session.Field != new Key.Path(node.Path)));

    private static Option<SKMatrix> Turn(LayoutNode layout, Option<Tweened> tween)
        => tween.Bind(static held => held.Transform).Map(matrix => layout.Turned(((SKMatrix44)matrix).Matrix, SKPoint.Empty)) || layout.Transform;

    private static Unit DrawSelf(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, float alpha) {
        SKRect local = SKRect.Create(layout.Frame.Size);
        RoleStyle style = layout.Style;
        Option<SKImageFilter> filter = layout.View.Style.Role.Filter(_ => !style.Filters.IsEmpty).Map(_ => new FillContext(pass, layout, context, local, 0))
            .Bind(fill => pass.Cache.Filters.GetOrAdd(fill.Key(style.FilterInputs),
                () => Filter.Chained(style.Filters, fill.Target, layout.LocalSubtreeBounds)));
        SKRect layerHint = filter.IsSome ? Filter.Expand(style.Filters, layout.LocalSubtreeBounds) : layout.LocalSubtreeBounds;
        Option<SKBlender> blend = layout.View.Style.Role.Bind(_ => style.Cascaded.Blend);
        blend.Iter(_ => canvas.ClipRect(layerHint, antialias: true));
        pass.Cache.Group(canvas, layerHint, alpha, filter, blend);
        layout.View.Behavior.Link.Iter(link => canvas.DrawUrlAnnotation(local, link.AbsoluteUri).Dispose());
        _ = Backdrops.Drawn(canvas, pass, layout, context, local);
        bool geometric = layout.HasBackground && pass.Outlined(layout, local, 0f).Exists(shape => Background(canvas, pass, layout, context, local, shape));
        _ = layout.View.Style.Role.Filter(_ => !geometric && !style.Shadows.IsEmpty).Iter(_ => Cast(canvas, pass, layout, local, layerHint));
        _ = layout switch {
            LayoutNode.Text text => pass.Painting.Entering.Filter(session => session.Field == new Key.Path(text.Path)).Match(
                Some: session => Drafted(canvas, pass, text, context, session.Selection),
                None: () => context.Color(text.Style.Text, text).Map(color => (text.View.Traced.Bind(static figure => figure switch {
                    Figure.Label label => Some(label),
                    Figure.Path or Figure.Region or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Points or Figure.Bars or Figure.Box or Figure.Field => None,
                }).Map(label => Marks.Label(canvas, pass, text, context, label, color))
                    || text.Inking.Stroked.Map(width => Outlined(canvas, pass, text, color, width)))
                    .IfNone(() => Typesetting.Paint(canvas, text.Typeset, text.Inking, text.Origin, color, pass.Cache)))
                    .IfNone(unit)),
            LayoutNode.Box => layout.View switch {
                View.Native => fun(() => canvas.DrawRect(local, s_clearPaint))(),
                View.Mark mark => context.Plot.Iter(plot => Marks.Mark(canvas, pass, layout, context,
                    pass.Painting.Tweens.Find(layout.Path).Bind(static held => held.Figure).IfNone(mark.Figure), plot)),
                View.Glyph { Icon: var icon } => Glyphed(canvas, pass, layout, context, icon),
                View.Image image => pass.Assets.Frame(layout, image, pass.Time(layout)).Iter(source => Pictured(canvas, pass, layout, context, image, source,
                    layout.Pictured(image))),
                View.Flex or View.Grid or View.List or View.Scroll or View.Layers or View.Fitted or View.Overflowing or View.Opening or View.Plotted or View.Text
                    or View.Component => unit,
            },
        };
        return layout.Children.IsEmpty switch {
            true => unit,
            false => Nested(canvas, pass, layout, context, local),
        };
    }

    private static Unit Nested(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, SKRect local) {
        PaintContext inner = context with {
            Plot = pass.Painting.Tweens.Find(layout.Path).Bind(static held => held.Plane).Map(plane => plane.In(layout.Data))
            || layout.Plotted(SKPoint.Empty) || context.Plot,
        };
        Option<SKPaint> fade = from scroller in pass.Painting.Scrollers.Find(layout.Path)
                               let length = scroller.Axis.Of(local.Size)
                               where length > 0f && (scroller.Fades.Start > 0f || scroller.Fades.End > 0f)
                               select pass.Cache.FadeMask((local.Location, (SKPoint)scroller.Axis.With(local.Location, scroller.Axis.Of(local.Location) + length),
                                   float.Min(scroller.Fades.Start, length / 2f) / length, float.Min(scroller.Fades.End, length / 2f) / length));
        fade.Iter(_ => pass.Cache.Group(canvas, local, isolate: true));
        Seq<LayoutNode> children = layout.PaintOrder;
        _ = (layout.ClipsContent || layout.View is View.Scroll, layout.View is View.Plotted) switch {
            (true, _) => Grouped(canvas, pass, inner, context, pass.Outlined(layout, local, 0f), children),
            (false, true) => pass.Outlined(layout, local, 0f).Match(
                Some: shape => toSeq(children.GroupAdjacent(static child => child.View is View.Mark))
                    .Iter(run => Grouped(canvas, pass, inner, context, run.Key ? Some(shape) : None, toSeq(run))),
                None: () => Grouped(canvas, pass, inner, context, None, children)),
            (false, false) => Grouped(canvas, pass, inner, context, None, children),
        };
        return fade.Iter(mask => canvas.DrawRect(local, mask));
    }

    private static Unit Grouped(SKCanvas canvas, PaintPass pass, PaintContext inner, PaintContext context, Option<Outline> clip, Seq<LayoutNode> nodes) {
        using SKAutoCanvasRestore clipped = new(canvas, doSave: clip.IsSome);
        clip.Iter(shape => shape.Clip(canvas, SKClipOperation.Intersect));
        return nodes.Iter(child => DrawNode(canvas, pass, child, inner, context.Snapped(pass.Painting.Shifts.Find(child.Path).IfNone(SKPoint.Empty))));
    }

    // --- [ELEVATION]

    private static void Cast(SKCanvas canvas, PaintPass pass, LayoutNode layout, SKRect local, SKRect layerHint) {
        Seq<(Shadow Shadow, SKColorF Color)> shadows = Shadows(layout.Style);
        (Seq<(Shadow Shadow, SKColorF Color)> inside, Seq<(Shadow Shadow, SKColorF Color)> outside) = shadows.Partition(static held => held.Shadow.Inside);
        _ = inside.Head.Bind(_ => pass.Outlined(layout, local, 0f)).Match(
            Some: _ => Inset(),
            None: () => pass.Cache.Cast(shadows).Iter(paint => Layering.Enter(canvas, layerHint, paint, pass.Cache.Precision)));

        Unit Inset() {
            Elevated(canvas, pass, layout, local, inside);
            return pass.Cache.Cast(outside).Iter(paint => Layering.Enter(canvas, layerHint, paint, pass.Cache.Precision));
        }
    }

    private static Seq<(Shadow Shadow, SKColorF Color)> Shadows(RoleStyle style) => style.Shadows.Choose(shadow => style.Color(shadow.Color).Map(color => (Shadow: shadow, Color: color))).Strict();

    private static void Elevated(SKCanvas canvas, PaintPass pass, LayoutNode layout, SKRect frame, Seq<(Shadow Shadow, SKColorF Color)> stack, Action? paint = null) {
        (Seq<(Shadow Shadow, SKColorF Color)> inside, Seq<(Shadow Shadow, SKColorF Color)> outside) = stack.Partition(static held => held.Shadow.Inside);
        Cast(outside, SKClipOperation.Difference, static shadow => shadow.Spread, static (surface, shape, _, paint) => shape.Draw(surface, paint));
        using (new SKAutoCanvasRestore(canvas, doSave: paint is not null))
            paint?.Invoke();
        Cast(inside, SKClipOperation.Intersect, static shadow => -shadow.Spread, static (surface, shape, reach, paint) => shape.Inset(surface, reach, paint));

        void Cast(Seq<(Shadow Shadow, SKColorF Color)> shadows, SKClipOperation side, Func<Shadow, float> offset, Action<SKCanvas, Outline, SKRect, SKPaint> draw)
            => shadows.Head.Bind(_ => pass.Outlined(layout, frame, 0f)).Iter(clip => {
                using SKAutoCanvasRestore clipped = new(canvas);
                clip.Clip(canvas, side);
                shadows.Iter(held => pass.Outlined(layout, frame, offset(held.Shadow)).Iter(shape => {
                    using SKAutoCanvasRestore moved = new(canvas);
                    canvas.Translate(held.Shadow.X, held.Shadow.Y);
                    draw(canvas, shape, SKRect.Inflate(frame, held.Shadow.Reach, held.Shadow.Reach), pass.Cache.Shadowed(held));
                }));
            });
    }

    // --- [BACKGROUND]

    private static bool Background(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, SKRect frame, Outline shape) {
        RoleStyle style = layout.Style;
        Seq<(Material Material, SKPaint Paint)> fills = style.Fills.Map((material, index) =>
            Fills.Painted(new FillContext(pass, layout, context, frame, index), material)
                .Map(paint => (Material: material, Paint: paint))).Somes().Strict();
        bool geometricShadow = !fills.IsEmpty || (!style.Strokes.IsEmpty && layout.Children.IsEmpty && layout.View is not (View.Text or View.Glyph or View.Image or View.Mark));
        Elevated(canvas, pass, layout, frame, geometricShadow ? Shadows(style) : [], () => {
            if (pass.Backdrop.IsNone && pass.Painting.Backed.Contains(layout.Path))
                shape.Draw(canvas, s_clearPaint);

            fills.Iter(fill => Fills.Draw(canvas, shape, frame, fill.Material, fill.Paint));
        });
        style.Strokes.Head.Bind(_ => pass.Outlined(layout, frame, -style.HalfStroke))
            .Map(rim => (Rim: rim, Bounding: layout.View.Behavior.Part.IsSome
                && style.Solid.Bind(value => context.Color(value,
                    layout)).ForAll(solid => solid.Contrast(layout.Cascade.Background) < layout.Cascade.Theme.Theme.Palette.Contrast.Mark)))
            .Iter(held => style.Strokes.Iter(stroke => context.Color(held.Bounding ? s_mark : stroke.Color, layout)
                .Iter(color => held.Rim.Draw(canvas, pass.Cache.Stroke(stroke, color, style[StyleLength.Stroke], 0u, (float)pass.Time(layout).TotalSeconds, None)))));
        return geometricShadow;
    }

    // --- [RING]

    private static Unit FocusRing(SKCanvas canvas, PaintPass pass, PlacedNode ring, float weight)
        => Placed(canvas, ring.Place, ring.Place.Clip, () => {
            pass.Cache.Group(canvas, ring.Frame, weight);
            canvas.Translate(ring.Frame.Location);
            Elevated(canvas, pass, ring.Layout, SKRect.Create(ring.Frame.Size), Shadows(ring.Style));
            return unit;
        });

    // --- [CONTENT]

    private static Unit Glyphed(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, Icon icon)
        => icon switch {
            Icon.Art art => pass.Art(layout, art).Map(media => (Media: media, Fitted: media.Fitted(layout.ContentBox))).Iter(held => held.Media.Draw(canvas,
                SKRect.Create(context.Pen(layout.Style).Snapped(held.Fitted.Location), held.Fitted.Size), pass.Time(layout), pass.Cache.Tint(art,
                    () => context.Color(layout.Style.Text, layout)))),
            Icon.Outlined { Shape: var shape } => Outline.Keyed(pass.Cache.Outlines, OutlineKey.Of(shape, layout, SKRect.Create(layout.Frame.Size), 0f)).ToOption()
                .Iter(outline => context.Color(layout.Style.Text, layout).Iter(color => outline.Draw(canvas, pass.Cache.Solid(color, None)))),
        };

    private static Unit Drafted(SKCanvas canvas, PaintPass pass, LayoutNode.Text text, PaintContext context, TextSelection draft) {
        (Typeset set, Inking inking) = pass.Cache.Draft(text, draft, pass.Painting.Shaping);
        return context.Color(text.Style.Text, text).IfSome(color => {
            Typesetting.Paint(canvas, set, inking, text.Origin, color, pass.Cache);
            draft.Caret.Map(index => set.CaretAt(index, draft.Affinity)).Iter(caret => {
                SKPaint paint = pass.Cache.Solid(color, None);
                SKRect primary = caret.Primary;
                canvas.DrawLine(text.Origin.X + primary.Left, text.Origin.Y + primary.Top, text.Origin.X + primary.Left, text.Origin.Y + primary.Bottom, paint);
                caret.Secondary.Iter(secondary => {
                    float tick = caret.IsRtl ? -3f : 3f;
                    canvas.DrawLine(text.Origin.X + primary.Left, text.Origin.Y + primary.Top, text.Origin.X + primary.Left + tick, text.Origin.Y + primary.Top, paint);
                    float mid = float.Lerp(secondary.Top, secondary.Bottom, 0.5f);
                    canvas.DrawLine(text.Origin.X + secondary.Left, text.Origin.Y + mid, text.Origin.X + secondary.Left, text.Origin.Y + secondary.Bottom, paint);
                });
            });
        });
    }

    private static Unit Outlined(SKCanvas canvas, PaintPass pass, LayoutNode.Text text, SKColorF color, float width) {
        using SKAutoCanvasRestore placed = new(canvas);
        canvas.Translate(text.Origin);
        canvas.DrawPath(pass.Cache.TextOutlines.GetOrAdd(text.Typeset, () => Typesetting.Outline(text.Typeset)), pass.Cache.Stroke(new Stroke(text.Style.Text), color, width,
            0u, 0f, None));
        return unit;
    }

    private static Unit Pictured(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, View.Image image, SKImage source, SKRect target) {
        SKRect full = SKRect.Create(source.Width, source.Height);
        SKRect natural = SKRect.Create(image.Source.Info.Width, image.Source.Info.Height);
        SKRect crop = image.Rules.Source.Filter(static rect => rect is { Width: > 0f, Height: > 0f })
            .Map(ImageFit.Mapping(natural, full).MapRect).IfNone(full);
        (SKImage ready, SKRect readySource, SKSamplingOptions sampling) = pass.Cache.PrepareImage(image.Source, source, crop, target, context.Device,
            image.Rules.Rendering, resample: image.Rules.Scale.IsNone);
        using SKAutoCanvasRestore restore = new(canvas);
        canvas.ClipRect(layout.ContentBox, antialias: true);
        return image.Rules.Scale.Match(
            Some: scale => pass.Cache.Valued.GetOrAdd((layout, ready, readySource, target, sampling), () => Marks.Valued(layout, scale, ready, readySource, target,
                sampling)).Iter(paint => canvas.DrawRect(target, paint)),
            None: () => fun(() => canvas.DrawImage(ready, readySource, target, sampling,
                pass.Cache.Solid(Some(ready).Filter(static held => held.IsAlphaOnly).Bind(_ => context.Lead(layout)).IfNone(SKColors.Black), None)))());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Fills {
    extension(LayoutNode parent) {
        internal Seq<LayoutNode> PaintOrder
            => parent.Style.Cascaded.Order.Filter(_ => parent.View.Style.Role.IsSome).Map(static order => order is StackingOrder.Reverse).IfNone(() =>
                (parent.View is View.List list && list.Rows.Is(StyleRole.Sheet))
                || (parent.Children.Count > 1 && parent.Children.ForAll(static child => child.View.Style.Role.Exists(static role => role.Is(StyleRole.Sheet)))))
                ? parent.Children.Rev() : parent.Children;
    }

    internal static Option<SKPaint> Painted(FillContext held, Material material)
        => material switch {
            Material.Solid solid => held.Color(solid.Color).Map(color => held.Pass.Cache.Solid(color, None)),
            Material.Hatch hatch => held.Pass.Cache.Brushes.GetOrAdd(held.Key(hatch.Inputs), () => held.Color(hatch.Color).Map(color => hatch.Lined(color, None))),
            Material.Skin => held.Pass.Cache.Solid(SKColors.Black, None),
            Material.Gradient or Material.Drawn or Material.Noise or Material.Image or Material.Art
                => held.Pass.Cache.Brushes.GetOrAdd(held.Key(material.Inputs), () => material.Shader(held.Target).Map(shader => shader.Using(owned => new SKPaint {
                    IsAntialias = true, Shader = owned, IsDither = material is Material.Gradient,
                }))),
        };

    internal static void Draw(SKCanvas canvas, Outline shape, SKRect frame, Material material, SKPaint paint) {
        using SKAutoCanvasRestore restore = new(canvas, doSave: material is Material.Hatch or Material.Skin);
        if (material is Material.Hatch or Material.Skin)
            shape.Clip(canvas, SKClipOperation.Intersect);

        if (material is Material.Skin skin)
            canvas.DrawImageNinePatch(skin.Source, skin.Center, frame, SKFilterMode.Linear, paint);
        else
            shape.Draw(canvas, paint);
    }
}
