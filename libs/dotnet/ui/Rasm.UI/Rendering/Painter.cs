using System.Numerics;
using Rasm.UI.Motion;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Context(SKMatrix Device, Func<StatePalette, Func<Seq<int>, SKColorF>> Palettes) {
    internal HashMap<Interaction, float> StateLayers { get; init; }
    internal Option<PlotFrame> Plot { get; init; }

    internal float Scale => Device.MapRadius(1f);

    internal Context Translated(SKPoint at) => this with { Device = Device.PreConcat(SKMatrix.CreateTranslation(at.X, at.Y)), Plot = Plot.Map(plot => plot.Translated(new SKPoint(-at.X, -at.Y))) };

    internal Option<SKColorF> Color(ColorValue value, LayoutNode layout, HashMap<Interaction, ColorValue> targets = default)
        => layout.Cascade.Theme.WithStateLayers(value, layout.Style, StateLayers, Palettes, targets, layout.View.Series);

    internal Option<SKColorF> Lead(LayoutNode layout) => (layout.Style.Strokes.Head.Map(static stroke => stroke.Color) || layout.Style.Solid).Bind(value => Color(value, layout));

    internal Pen Pen(RoleStyle style) => new(style.Metrics[Metric.Stroke], style.Metrics[Metric.Spacing]) { Device = Device, Icon = style.Metrics[Metric.Icon] };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Painter {

    // --- [SCENES]

    internal sealed record Pass(PaintCache Cache, Mount Mount, HashMap<InteractionState, float> StateLayers, NodaTime.Duration Now) {
        internal HashSet<Seq<Key>> Live { get; } = Cache.Moving.Union(StateLayers.Keys.Map(static key => key.Path)).Union(Mount.Animations.Morphing);

        internal float Clock => (float)Now.TotalSeconds;

        internal Option<SKPoint> PointerAt(LayoutNode layout)
            => from at in Mount.Routing.Pointer where Mount.Hover.Exists(hovered => hovered == layout.Path) from frame in Mount.Scene.Frame(layout.Path) select at - frame.Location;

        internal Option<Outline> Outlined(LayoutNode layout, SKRect frame, float offset) => Outline.Of(Mount.Scene.Outlines, layout, frame, offset).ToOption();
    }

    internal static Fin<Unit> Paint(SKCanvas canvas, SKMatrix transform, PaintCache cache, Mount mount, SKRegion damage, NodaTime.Duration now, Option<Seq<Key>> popup) {
        Scene scene = mount.Scene;
        return cache.Retain(scene, mount.Animations.Leaving.Map(static left => left.Last), transform.MapRadius(1f)).Map(_ => {
            Pass pass = new(cache, mount, mount.StateLayers(now), now);
            Option<(LayoutNode Root, SKPoint Origin, Seq<LayoutNode> Layers, Func<Seq<Key>, bool> Shown)> shown = popup.Match(
                Some: path => from layer in scene.Layers.Find(held => held.Path == path)
                              from hosted in mount.Hosted.Find(held => held is Hosted.Popup && held.Path == path)
                              select (layer, hosted.Frame.Location, Seq<LayoutNode>(), fun((Seq<Key> node) => node.StartsWith(path))),
                None: () => Some((scene.Layout, SKPoint.Empty, scene.Layers.Filter(held => !scene.Popups.Contains(held.Path)), fun((Seq<Key> node) => !scene.Popups.Exists(root => node.StartsWith(root))))));
            cache.Framed(pass);
            using SKAutoCanvasRestore restore = new(canvas);
            canvas.SetMatrix(in transform);
            canvas.ClipRegion(damage);
            canvas.Clear(SKColors.Transparent);
            return shown.Iter(held => {
                canvas.Translate(-held.Origin.X, -held.Origin.Y);
                Context top = new(canvas.TotalMatrix, cache.Palettes);
                DrawNode(canvas, pass, held.Root, top, SKPoint.Empty);
                scene.Fragments.Filter((plot, _) => held.Shown(plot)).Iter((plot, fragment) => Fragment(canvas, pass, plot, fragment));
                mount.Animations.Leaving.Filter(left => held.Shown(left.Last.Path)).Iter(left => Departed(canvas, pass, left));
                held.Layers.Iter(layer => DrawNode(canvas, pass, layer, top, SKPoint.Empty));
                pass.StateLayers.Filter((key, _) => key.Interaction == Interaction.Focused && held.Shown(key.Path)).Iter((key, weight) => scene.FocusRing(key.Path).Iter(ring => FocusRing(canvas, pass, ring, weight)));
            });
        });
    }

    private static void Fragment(SKCanvas canvas, Pass pass, Seq<Key> plot, LayoutNode fragment)
        => (from layout in pass.Mount.Scene.Index.Find(plot)
            from place in pass.Mount.Scene.Places.Find(plot)
            select new PlacedNode(layout, place)).Iter(held => {
                using SKAutoCanvasRestore restore = new(canvas);
                canvas.Concat(held.Place.Transform);
                canvas.ClipRect(held.Layout.View.Clips(fragment.View) ? SKRect.Intersect(held.Place.Clip, held.Frame) : held.Place.Clip, antialias: true);
                DrawNode(canvas, pass, fragment, new Context(canvas.TotalMatrix, pass.Cache.Palettes) { Plot = held.Place.Plotted(held.Layout) }, held.Frame.Location + pass.Mount.Scene.Shift(held.Layout, fragment));
            });

    private static void Departed(SKCanvas canvas, Pass pass, ExitTransition left) {
        using SKAutoCanvasRestore restore = new(canvas);
        canvas.Concat(left.Place.Transform);
        canvas.ClipRect(left.Place.Clip, antialias: true);
        canvas.Translate(left.At);
        DrawLive(canvas, pass, left.Last, new Context(canvas.TotalMatrix, pass.Cache.Palettes) { Plot = left.Place.Plot }.Translated(left.At), Some(new Tween(left.Last.Frame, left.Opacity.At(pass.Now))));
    }

    // --- [NODES]

    private static void DrawNode(SKCanvas canvas, Pass pass, LayoutNode layout, Context context, SKPoint origin) {
        SKPoint at = origin + layout.Frame.Location;
        using SKAutoCanvasRestore placed = new(canvas);
        canvas.Translate(at);
        Context own = context.Translated(at);
        SKDrawable drawable = pass.Live.Contains(layout.Path) || (layout.View.Role.IsNone && !context.StateLayers.IsEmpty) ? Live() : Recorded();
        canvas.DrawDrawable(drawable, 0f, 0f);

        Leaf Live() {
            Leaf leaf = pass.Cache.Leaves.GetOrAdd(layout, () => new Leaf(layout, pass, own));
            leaf.Drawn.Swap(held => held with { Context = own });
            return leaf;
        }

        SKDrawable Recorded() {
            Context still = own with { StateLayers = [] };
            float alpha = layout.Alpha(pass.Cache.Space);
            SKDrawable recorded = pass.Cache.Recordings.GetOrAdd(
                (layout, still with { Device = own.Device with { TransX = own.Device.TransX - MathF.Floor(own.Device.TransX), TransY = own.Device.TransY - MathF.Floor(own.Device.TransY) } }, alpha,
                    pass.Live.Filter(held => held.StartsWith(layout.Path))),
                () => {
                    using SKPictureRecorder recorder = new();
                    DrawSelf(recorder.BeginRecording(layout.LocalSubtreeBounds, useRTree: true), pass, layout, still, alpha);
                    return recorder.EndRecordingAsDrawable();
                });
            layout.Transform.Iter(turn => canvas.Concat((SKMatrix44)turn));
            return recorded;
        }
    }

    private static void DrawLive(SKCanvas canvas, Pass pass, LayoutNode layout, Context context, Option<Tween> tween) {
        tween.Iter(held => canvas.Translate(held.Shift(layout)));
        tween.Filter(held => held.Frame.Size != layout.Frame.Size).Iter(held => canvas.ClipRect(SKRect.Create(held.Frame.Size), antialias: true));
        Turn(pass, layout).Iter(turn => canvas.Concat((SKMatrix44)turn));
        if (!canvas.QuickReject(layout.LocalSubtreeBounds))
            DrawSelf(canvas, pass, layout, context with { Device = canvas.TotalMatrix, StateLayers = StateLayers(pass, layout, context) }, tween.Map(static held => (float)held.Alpha).IfNone(() => layout.Alpha(pass.Cache.Space)));
    }

    private static void DrawSelf(SKCanvas canvas, Pass pass, LayoutNode layout, Context context, float alpha) {
        SKRect local = SKRect.Create(layout.Frame.Size);
        RoleStyle style = layout.Style;
        Option<SKImageFilter> filter = layout.View.Role.Filter(_ => !style.Filters.IsEmpty).Map(_ => new FillContext(pass, layout, context, local, 0))
            .Bind(fill => pass.Cache.Filters.GetOrAdd(fill.Key(0f, layout.Timed, style.Pointing), () => Filter.Chained(style.Filters, fill.Target)));
        if (alpha < 1f || filter.IsSome)
            canvas.SaveLayer(new SKCanvasSaveLayerRec { Paint = pass.Cache.Opacity(alpha, filter), Flags = pass.Cache.Layer(style.Cascaded.Blend) });
        layout.View.Link.Iter(link => canvas.DrawUrlAnnotation(local, link.AbsoluteUri).Dispose());
        bool filled = layout.HasBackground && pass.Outlined(layout, local, 0f).Exists(shape => Background(canvas, pass, layout, context, local, shape));
        if (layout.View.Role.IsSome && !filled && Shadows(layout.Cascade.Theme, style) is { IsEmpty: false } casts) canvas.SaveLayer(new SKCanvasSaveLayerRec { Paint = pass.Cache.Cast(casts), Flags = pass.Cache.Precision });
        Action<SKCanvas, Pass, LayoutNode, Context, SKRect> content = layout.View.NativeSlot.IsSome
            ? static (surface, _, _, _, bounds) => surface.DrawRect(bounds, s_clearPaint)
            : static (surface, draw, node, state, _) => node.Switch(
                (Canvas: surface, Pass: draw, Context: state, Under: node.Inner.Background),
                box: static (held, box) => Contained(held.Canvas, held.Pass, box, held.Context, held.Under),
                text: static (held, text) => DrawText(held.Canvas, held.Pass, text, held.Context, held.Under));
        content(canvas, pass, layout, context, local);
        if (layout.Children.IsEmpty) return;
        Context inner = context with { Plot = pass.Mount.Animations.Planes.Find(layout.Path).Map(plane => plane.At(pass.Now).In(layout.Data)) || layout.Plotted(SKPoint.Empty) || context.Plot };
        Option<SKPaint> fade = from edge in layout.View.Role.Map(_ => style.Metrics[Metric.EdgeFade])
                               where edge > 0f
                               from scroll in pass.Mount.Scene.Scroller(layout.Path)
                               let hidden = (Before: scroll.Value > 0f, After: scroll.Value < scroll.Overflow.Max)
                               let length = scroll.Axis.Of(local.Size)
                               where (hidden.Before || hidden.After) && length > 0f
                               select pass.Cache.FadeMask((local.Location, (SKPoint)scroll.Axis.With(local.Location, scroll.Axis.Of(local.Location) + length), hidden.Before, hidden.After, float.Min(edge, length / 2f) / length));
        fade.Iter(_ => canvas.SaveLayer(local, paint: null));
        toSeq(layout.Children.GroupAdjacent(child => layout.View.Clips(child.View))).Iter(run => {
            using SKAutoCanvasRestore clipped = new(canvas, doSave: run.Key);
            (run.Key ? pass.Outlined(layout, local, 0f) : None).Iter(shape => shape.Clip(canvas, SKClipOperation.Intersect));
            toSeq(run).Iter(child => DrawNode(canvas, pass, child, inner, pass.Mount.Scene.Shift(layout, child)));
        });
        fade.Iter(mask => canvas.DrawRect(local, mask));
    }

    private static HashMap<Interaction, float> StateLayers(Pass pass, LayoutNode layout, Context context)
        => (toHashMap(toSeq(Interaction.Items).Choose(interaction => pass.StateLayers.Find(new InteractionState(layout.Path, interaction)).Map(weight => (interaction, weight)))), layout.View.Role) switch {
            ( { IsEmpty: true }, { IsNone: true }) => context.StateLayers,
            (var own, _) => own,
        };

    private static Option<Matrix4x4> Turn(Pass pass, LayoutNode layout) => pass.Mount.Animations.Transforms.Find(layout.Path).Map(transform => layout.Turned(transform.At(pass.Now).Matrix, Vector2.Zero)) || layout.Transform;

    // --- [LEAVES]

    internal sealed class Leaf(LayoutNode layout, Pass pass, Context context) : SKDrawable {
        internal Atom<(Pass Pass, Context Context)> Drawn { get; } = Atom((Pass: pass, Context: context));

        private Option<Tween> Tween => Drawn.Value.Pass.Mount.Animations.Transitions.Find(layout.Path).Map(transition => transition.At(Drawn.Value.Pass.Now));

        protected override void OnDraw(SKCanvas canvas) => DrawLive(canvas, Drawn.Value.Pass, layout, Drawn.Value.Context, Tween);

        protected override SKRect OnGetBounds() {
            SKRect reach = layout.LocalSubtreeBounds;
            SKRect turned = Turn(Drawn.Value.Pass, layout).Map(matrix => ((SKMatrix44)matrix).Matrix.MapRect(reach)).IfNone(reach);
            return SKRect.Union(SKRect.Union(reach, turned), Tween.Map(held => Place.Absolute(turned, held.Shift(layout))).IfNone(turned));
        }
    }

    // --- [ELEVATION]

    private static readonly SKPaint s_clearPaint = new() { IsAntialias = true, BlendMode = SKBlendMode.Clear };

    private static Seq<(Shadow Shadow, SKColorF Color)> Shadows(Theme theme, RoleStyle style)
        => style.Shadows.Choose(shadow => theme.Color(shadow.Color, style).Map(color => (Shadow: shadow, Color: color))).Strict();

    private static void Elevated(SKCanvas canvas, Pass pass, LayoutNode layout, SKRect frame, Seq<(Shadow Shadow, SKColorF Color)> stack, Seq<Action<SKCanvas>> fills) {
        (Seq<(Shadow Shadow, SKColorF Color)> inside, Seq<(Shadow Shadow, SKColorF Color)> outside) = stack.Partition(static held => held.Shadow.Inside);
        Cast(canvas, pass, layout, frame, outside);
        using (new SKAutoCanvasRestore(canvas)) fills.Iter(fill => fill(canvas));
        Cast(canvas, pass, layout, frame, inside);
    }

    private static void Cast(SKCanvas canvas, Pass pass, LayoutNode layout, SKRect frame, Seq<(Shadow Shadow, SKColorF Color)> shadows) {
        using SKAutoCanvasRestore clipped = new(canvas, doSave: !shadows.IsEmpty);
        shadows.Head.Iter(lead => pass.Outlined(layout, frame, 0f).Iter(shape => shape.Clip(canvas, lead.Shadow.Inside ? SKClipOperation.Intersect : SKClipOperation.Difference)));
        shadows.Iter(held => {
            using SKAutoCanvasRestore moved = new(canvas);
            Shadow shadow = held.Shadow;
            canvas.Translate(shadow.X, shadow.Y);
            pass.Outlined(layout, frame, shadow.Inside ? -shadow.Spread : shadow.Spread).Iter(shape => {
                SKPaint paint = pass.Cache.Shadowed(held);
                Option<float> inset = shadow.Inside ? Some(Shadow.Outset([shadow with { Inside = false, Spread = MathF.Abs(shadow.Spread) }])) : None;
                inset.Match(Some: reach => shape.Inset(canvas, SKRect.Inflate(frame, reach, reach), paint), None: () => shape.Draw(canvas, paint));
            });
        });
    }

    // --- [BACKGROUND]

    private static bool Background(SKCanvas canvas, Pass pass, LayoutNode layout, Context context, SKRect frame, Outline shape) {
        RoleStyle style = layout.Style;
        if (pass.Mount.Scene.Backdrops.Contains(layout.Path)) {
            shape.Draw(canvas, s_clearPaint);
            return true;
        }

        Seq<Action<SKCanvas>> fills = style.Fills.Map((fill, index) => Fills.Fill(new FillContext(pass, layout, context, frame, index), fill, shape)).Somes().Strict();
        Elevated(canvas, pass, layout, frame, fills.IsEmpty ? [] : Shadows(layout.Cascade.Theme, style), fills);
        style.Strokes.Head.Bind(_ => pass.Outlined(layout, frame, -style.HalfStroke)).Iter(rim => {
            SKColorF under = layout.Cascade.Background;
            bool bounding = layout.View.Part.IsSome && style.Solid.Bind(value => layout.Cascade.Theme.Color(value, style)).ForAll(solid => solid.Contrast(under) < layout.Cascade.Theme.Floor(Tone.Border));
            style.Strokes.Iter(stroke => context.Color(stroke.Color, layout)
                .Map(color => bounding ? layout.Cascade.Theme.Legible(style, under, color, Tone.Border) : color)
                .Iter(color => rim.Draw(canvas, pass.Cache.Stroke(stroke, color, style.Metrics[Metric.Stroke], 0u, pass.Clock, None))));
        });
        return !fills.IsEmpty;
    }

    // --- [RING]

    private static void FocusRing(SKCanvas canvas, Pass pass, PlacedNode ring, float weight) {
        using SKAutoCanvasRestore restore = new(canvas);
        canvas.Concat(ring.Place.Transform);
        canvas.ClipRect(ring.Place.Clip, antialias: true);
        if (weight < 1f)
            canvas.SaveLayer(new SKCanvasSaveLayerRec { Paint = pass.Cache.Opacity(weight, None), Flags = pass.Cache.Precision });
        canvas.Translate(ring.Frame.Location);
        Elevated(canvas, pass, ring.Layout, SKRect.Create(ring.Frame.Size), Shadows(ring.Layout.Cascade.Theme, ring.Style), []);
    }

    // --- [CONTENT]

    private static void Contained(SKCanvas canvas, Pass pass, LayoutNode.Box layout, Context context, SKColorF under)
        => layout.View.SwitchPartially(
            (Canvas: canvas, Pass: pass, Layout: layout, Context: context, Under: under),
            mark: static (held, mark) => held.Context.Plot.Iter(plot => Marks.Mark(held.Canvas, held.Pass, held.Layout, held.Context, held.Pass.Mount.Animations.Figures.Find(held.Layout.Path).Map(figure => figure.At(held.Pass.Now)).IfNone(mark.Figure), plot)),
            glyph: static (held, glyph) => held.Pass.Cache.Art(held.Layout, glyph.Art).Iter(media => {
                SKRect fitted = media.Fitted(held.Layout.ContentBox);
                media.Draw(held.Canvas, SKRect.Create(held.Context.Pen(held.Layout.Style).Snapped(fitted.Location), fitted.Size),
                    held.Pass.Cache.Tint(media, glyph.Art, () => held.Context.Color(held.Layout.Style.Text, held.Layout).Map(resolved => held.Layout.Cascade.Theme.Legible(held.Layout.Style, held.Under, resolved, Tone.Border))));
            }),
            image: static (held, image) => Image(held.Canvas, held.Pass, held.Layout, held.Context, image));

    private static void DrawText(SKCanvas canvas, Pass pass, LayoutNode.Text layout, Context context, SKColorF under)
        => context.Color(layout.Style.Text, layout).Map(resolved => layout.Cascade.Theme.Legible(layout.Style, under, resolved, Tone.Text)).Iter(legible =>
            layout.View.Traced.Bind(static figure => Optional(figure as Figure.Label)).Match(
                Some: label => Marks.Label(canvas, pass, layout, context, label, legible),
                None: () => layout.Typeset.Style.Stroked.Match(
                Some: width => {
                    using SKAutoCanvasRestore placed = new(canvas);
                    canvas.Translate(layout.Origin);
                    canvas.DrawPath(pass.Cache.TextOutlines.GetOrAdd(layout.Typeset, () => Typesetting.Outline(layout.Typeset)), pass.Cache.Stroke(new Stroke(layout.Style.Text), legible, width, 0u, 0f, None));
                },
                None: () => Typesetting.Paint(canvas, layout.Typeset, layout.Origin, pass.Cache.Raster, legible, pass.Cache.Blobs))));

    // --- [IMAGES]

    private static void Image(SKCanvas canvas, Pass pass, LayoutNode layout, Context context, View.Image image) {
        SKRect content = layout.ContentBox;
        pass.Cache.Frame(layout, image, pass.Now).Iter(source => {
            SKRect target = image.Fit.Fitted(content, image.Source.Info.Size);
            SKRect device = context.Device.MapRect(target);
            SKSamplingOptions sampling = image.Rendering.Sampling(MathF.Min(device.Width / source.Width, device.Height / source.Height));
            using SKAutoCanvasRestore restore = new(canvas);
            canvas.ClipRect(content, antialias: true);
            image.Scale.Match(
                Some: scale => pass.Cache.Valued.GetOrAdd((layout, source, target, sampling), () => Marks.Valued(layout, scale, source, target, sampling)).Iter(paint => canvas.DrawRect(target, paint)),
                None: () => canvas.DrawImage(source, target, sampling, (source.IsAlphaOnly ? context.Lead(layout) : None).IfNone(SKColors.Black) switch {
                    var color => pass.Cache.Images.GetOrAdd((layout, color), () => new SKPaint { IsAntialias = true, Blender = layout.Style.Cascaded.Blend.ValueUnsafe(), ColorF = color }),
                }));
        });
    }
}
