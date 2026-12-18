using System.Numerics;
using Rasm.UI.Editing;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Painting {
    internal Painting(LayoutNode root, Shaping shaping, NodaTime.Duration now) => (Root, Shaping, Now) = (root, shaping, now);

    public SKRect Bounds => Root.SubtreeBounds;

    public Option<Seq<SKRect>> Placed(params Seq<Key> nodes) {
        Seq<LayoutNode> laid = Root.Preorder.Strict();
        Placements places = new(toHashMap(laid.Map(static held => (held.Path, held))), [], SKRect.Create(Root.Frame.Size));
        return nodes.Traverse(node => laid.Find(held => node.Ends(held.Path)).Bind(held => places.Frame(held.Path))).As();
    }

    public bool Extended
        => Root.Cascade.Theme.Host.Headroom > 1f
            || (Root.Cascade.Theme.Theme.Palette.Gamut.Rgb is var gamut
                && (gamut.ChromaticityR, gamut.ChromaticityG, gamut.ChromaticityB, gamut.WhitePoint)
                    != (RgbConfiguration.StandardRgb.ChromaticityR, RgbConfiguration.StandardRgb.ChromaticityG, RgbConfiguration.StandardRgb.ChromaticityB,
                        RgbConfiguration.StandardRgb.WhitePoint))
            || !Root.Bearing(NodeTrait.Extended).IsEmpty;

    internal bool Blends => Roots.Exists(static root => !root.Bearing(NodeTrait.Blended).IsEmpty);

    internal Seq<LayoutNode> Roots => (Root.Cons(Leaving.Map(static left => left.Last)) + Overlays.Values.ToSeq().Map(static held => held.Overlay)).Strict();

    internal LayoutNode Root { get; }
    internal Shaping Shaping { get; }
    internal NodaTime.Duration Now { get; }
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

internal sealed record PaintContext(SKMatrix Device) {

    // --- [PLACEMENT]

    private const float Phases = 64f;

    internal HashMap<StyleState, float> Tones { get; init; }
    internal Option<PlotFrame> Plot { get; init; }
    internal Seq<Unicolour> Series { get; init; }

    internal float Scale => Device.MapRadius(1f);

    internal SKMatrix Grid => Device with { TransX = Phased(Device.TransX), TransY = Phased(Device.TransY) };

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

    private static float Phased(float offset) {
        float aligned = MathF.Round(offset * Phases, MidpointRounding.ToEven) / Phases;
        return aligned - MathF.Floor(aligned);
    }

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

    private Option<SKColorF> Painted(LayoutNode layout, RoleStyle style, ColorValue value) => style.Color(Seried(value, layout, style));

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

internal sealed record PaintPass(PaintCache Cache, Painting Painting) {
    internal HashSet<Seq<Key>> Live { get; } = Cache.Moving.Union(Painting.Tweens.Keys).Union(Painting.Tones.Keys)
        .Union(Painting.Entering.Bind(session => Painting.Root.Preorder.Find(layout => new Key.Path(layout.Path) == session.Field)).Map(static layout => layout.Path).ToSeq());

    internal float Clock => (float)Painting.Now.TotalSeconds;

    internal PaintContext Context(SKMatrix device) => new(device) { Series = Cache.Series };

    internal Option<SKPoint> PointerAt(LayoutNode layout) => Painting.Pointer.Filter(held => held.Path == layout.Path).Map(static held => held.At);

    internal Option<Outline> Outlined(LayoutNode layout, SKRect frame, float offset) => Outline.Of(Cache.Outlines, layout, frame, offset).ToOption();
}

internal sealed record FillKey(LayoutNode Layout, int Index, HashMap<StyleState, float> Tones, SKRect Frame, float Scale, float Clock, Option<SKPoint> Pointer);

internal sealed record FillContext(PaintPass Pass, LayoutNode Layout, PaintContext Context, SKRect Frame, int Index) {
    internal Option<SKBlender> Blend { get; init; }

    internal Option<SKColorF> Color(ColorValue value) => Context.Color(value, Layout);

    internal FillKey Key(float scale, PaintInputs inputs)
        => new(Layout, Index, Context.Tones, Frame, scale,
            inputs.Timed || inputs.Arts.Exists(icon => icon switch {
                Icon.Art art => Pass.Cache.Art(Layout, art).Exists(static media => media.Animated),
                Icon.Outlined => false,
            }) ? Pass.Clock : 0f,
            inputs.Pointing ? Pass.PointerAt(Layout) : None);

    internal PaintTarget Target
        => new(Frame, Color, length => Layout.Style[length], icon => icon switch {
            Icon.Art art => Pass.Cache.Art(Layout, art).Bind(static media => media.Still),
            Icon.Outlined { Shape: var shape } => Color(Layout.Style.Text).Bind(color => Pass.Cache.Glyph(OutlineKey.Glyph(shape, Layout, shape.Set.Box), color)),
        }) {
            Corners = Layout.Corners, Clock = Pass.Clock, Pointer = Pass.PointerAt(Layout),
        };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Painter(PaintDevice device, SKImageInfo target, SKSurfaceProperties properties) : IDisposable {

    // --- [STATE]

    private static readonly SKPaint s_clearPaint = new() { IsAntialias = true, BlendMode = SKBlendMode.Clear };
    private static readonly ColorValue s_ground = new ColorValue.Ground();
    private static readonly ColorValue s_mark = new ColorValue.Ink(Ink.Mark);

    private readonly PaintCache _cache = new(device, target, properties);

    public IO<Unit> Draw(SKCanvas canvas, Painting painting, Seq<SKRect> damage) => IO.lift(() => Damaged(canvas, painting, damage));

    public void Dispose() => _cache.Dispose();

    // --- [PANES]

    internal static Fin<Unit> Painted(SKCanvas canvas, PaintCache cache, Painting painting, Option<(Composition Composition, SKRect Frame, float Scale)> capture = default)
        => cache.Retain(painting, canvas.TotalMatrix.MapRadius(1f)).Map(_ => Drawn(canvas, new PaintPass(cache, painting), capture));

    private Fin<Unit> Damaged(SKCanvas canvas, Painting painting, Seq<SKRect> damage) {
        using SKAutoCanvasRestore restore = new(canvas);
        using SKPath area = Outline.Built(builder => (damage.IsEmpty ? [painting.Bounds] : damage).Iter(rect => builder.AddRect(rect)));
        canvas.ClipPath(area);
        canvas.Clear(SKColors.Transparent);
        return Painted(canvas, _cache, painting);
    }

    private static Unit Drawn(SKCanvas canvas, PaintPass pass, Option<(Composition Composition, SKRect Frame, float Scale)> capture) {
        pass.Cache.Framed(pass);
        Grounded(canvas, pass, pass.Painting.Root);
        capture.Iter(held => Backdrops.Drawn(canvas, pass, held.Composition, held.Frame, held.Scale));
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
            where !root.HasBackground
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
        PaintContext own = context.Translated(at);
        canvas.DrawDrawable(pass.Live.Contains(layout.Path) || layout.Shifting || (layout.View.Style.Role.IsNone && !context.Tones.IsEmpty)
            ? pass.Cache.Leaves.GetOrAdd(layout, () => new Leaf(layout, pass, own)).Moved(own)
            : Recorded(canvas, pass, layout, own), 0f, 0f);
        return unit;
    }

    private static SKDrawable Recorded(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext own) {
        PaintContext still = own with { Tones = [] };
        float alpha = layout.Alpha;
        SKDrawable recorded = pass.Cache.Recordings.GetOrAdd((layout, still with { Device = own.Grid }, alpha, pass.Live.Filter(held => held.StartsWith(layout.Path))),
            () => Recording(pass, layout, still, alpha));
        layout.Transform.Iter(turn => canvas.Concat(in turn));
        return recorded;
    }

    private static SKDrawable Recording(PaintPass pass, LayoutNode layout, PaintContext still, float alpha) {
        using SKPictureRecorder recorder = new();
        DrawSelf(recorder.BeginRecording(layout.LocalSubtreeBounds, useRTree: true), pass, layout, still, alpha);
        return recorder.EndRecordingAsDrawable();
    }

    internal static Unit DrawLive(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, Option<Tweened> tween) {
        tween.Iter(held => canvas.Translate(held.Shift));
        tween.Bind(static held => held.Clip).Iter(size => canvas.ClipRect(SKRect.Create(size), antialias: true));
        Turn(layout, tween).Iter(turn => canvas.Concat(in turn));
        return canvas.QuickReject(layout.LocalSubtreeBounds) switch {
            true => unit,
            false => DrawSelf(canvas, pass, layout, context with {
                Device = canvas.TotalMatrix,
                Tones = pass.Painting.Tones.Find(layout.Path).Filter(static own => !own.IsEmpty).IfNone(() => layout.View.Style.Role.IsNone ? context.Tones : []),
            }, tween.Bind(static held => held.Opacity).IfNone(layout.Alpha)),
        };
    }

    internal static Option<SKMatrix> Turn(LayoutNode layout, Option<Tweened> tween)
        => tween.Bind(static held => held.Transform).Map(matrix => layout.Turned(((SKMatrix44)matrix).Matrix, SKPoint.Empty)) || layout.Transform;

    private static Unit DrawSelf(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, float alpha) {
        SKRect local = SKRect.Create(layout.Frame.Size);
        RoleStyle style = layout.Style;
        Option<SKImageFilter> filter = layout.View.Style.Role.Filter(_ => !style.Filters.IsEmpty).Map(_ => new FillContext(pass, layout, context, local, 0))
            .Bind(fill => pass.Cache.Filters.GetOrAdd(fill.Key(0f, style.Inputs), () => Filter.Chained(style.Filters, fill.Target, layout.LocalSubtreeBounds)));
        pass.Cache.Opacity(alpha, filter).Iter(paint => canvas.SaveLayer(new SKCanvasSaveLayerRec { Paint = paint, Flags = pass.Cache.Layer(style.Cascaded.Blend) }));
        layout.View.Behavior.Link.Iter(link => canvas.DrawUrlAnnotation(local, link.AbsoluteUri).Dispose());
        bool filled = layout.HasBackground && pass.Outlined(layout, local, 0f).Exists(shape => Background(canvas, pass, layout, context, local, shape));
        layout.View.Style.Role.Filter(_ => !filled).Bind(_ => pass.Cache.Cast(Shadows(style))).Iter(cast => canvas.SaveLayer(new SKCanvasSaveLayerRec {
            Paint = cast,
            Flags = pass.Cache.Precision,
        }));
        _ = layout switch {
            LayoutNode.Text text => pass.Painting.Entering.Filter(session => session.Field == new Key.Path(text.Path)).Match(
                Some: session => Drafted(canvas, pass, text, context, session.Selection),
                None: () => context.Color(text.Style.Text, text).Map(color => (text.View.Traced.Bind(static figure => figure switch {
                    Figure.Label label => Some(label),
                    Figure.Path or Figure.Region or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Points or Figure.Bars or Figure.Box or Figure.Field => None,
                }).Map(label => Marks.Label(canvas, pass, text, context, label, color))
                    || text.Inking.Stroked.Map(width => Outlined(canvas, pass, text, color, width)))
                    .IfNone(fun(() => Typesetting.Paint(canvas, text.Typeset, text.Inking, text.Origin, pass.Cache.Raster, color, pass.Cache.Blobs))))
                    .IfNone(unit)),
            LayoutNode.Box => layout.View switch {
                View.Native => fun(() => canvas.DrawRect(local, s_clearPaint))(),
                View.Mark mark => context.Plot.Iter(plot => Marks.Mark(canvas, pass, layout, context,
                    pass.Painting.Tweens.Find(layout.Path).Bind(static held => held.Figure).IfNone(mark.Figure), plot)),
                View.Glyph { Icon: var icon } => Glyphed(canvas, pass, layout, context, icon),
                View.Image image => pass.Cache.Frame(layout, image, pass.Painting.Now).Iter(source => Pictured(canvas, pass, layout, context, image, source,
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
        fade.Iter(_ => canvas.SaveLayer(local, paint: null));
        toSeq(layout.PaintOrder.GroupAdjacent(child => (layout.View.Style.Role.IsSome && layout.Style.Cascaded.Clips)
            || layout.View.Clips(child.View))).Iter(run => Grouped(canvas, pass, layout, inner, context, local, run));
        return fade.Iter(mask => canvas.DrawRect(local, mask));
    }

    private static Unit Grouped(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext inner, PaintContext context, SKRect local, IGrouping<bool, LayoutNode> run) {
        using SKAutoCanvasRestore clipped = new(canvas, doSave: run.Key);
        (run.Key ? pass.Outlined(layout, local, 0f) : None).Iter(shape => shape.Clip(canvas, SKClipOperation.Intersect));
        return toSeq(run).Iter(child => DrawNode(canvas, pass, child, inner, context.Snapped(pass.Painting.Shifts.Find(child.Path).IfNone(SKPoint.Empty))));
    }

    // --- [ELEVATION]

    private static Seq<(Shadow Shadow, SKColorF Color)> Shadows(RoleStyle style)
        => style.Shadows.Choose(shadow => style.Color(shadow.Color).Map(color => (Shadow: shadow, Color: color))).Strict();

    private static void Elevated(SKCanvas canvas, PaintPass pass, LayoutNode layout, SKRect frame, Seq<(Shadow Shadow, SKColorF Color)> stack, Seq<Action<SKCanvas>> fills) {
        (Seq<(Shadow Shadow, SKColorF Color)> inside, Seq<(Shadow Shadow, SKColorF Color)> outside) = stack.Partition(static held => held.Shadow.Inside);
        Cast(outside, SKClipOperation.Difference, static shadow => shadow.Spread, static (surface, shape, _, paint) => shape.Draw(surface, paint));
        using (new SKAutoCanvasRestore(canvas)) fills.Iter(fill => fill(canvas));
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
        Seq<Action<SKCanvas>> fills = style.Fills.Map((fill, index) => Fills.Fill(new FillContext(pass, layout, context, frame, index), fill, shape)).Somes().Strict();
        Elevated(canvas, pass, layout, frame, fills.IsEmpty ? [] : Shadows(style),
            pass.Painting.Backed.Contains(layout.Path) ? [surface => shape.Draw(surface, s_clearPaint), .. fills] : fills);
        style.Strokes.Head.Bind(_ => pass.Outlined(layout, frame, -style.HalfStroke))
            .Map(rim => (Rim: rim, Bounding: layout.View.Behavior.Part.IsSome
                && style.Solid.Bind(value => context.Color(value,
                    layout)).ForAll(solid => solid.Contrast(layout.Cascade.Background) < layout.Cascade.Theme.Theme.Palette.Contrast.Mark)))
            .Iter(held => style.Strokes.Iter(stroke => context.Color(held.Bounding ? s_mark : stroke.Color, layout)
                .Iter(color => held.Rim.Draw(canvas, pass.Cache.Stroke(stroke, color, style[StyleLength.Stroke], 0u, pass.Clock, None)))));
        return !fills.IsEmpty;
    }

    // --- [RING]

    private static Unit FocusRing(SKCanvas canvas, PaintPass pass, PlacedNode ring, float weight)
        => Placed(canvas, ring.Place, ring.Place.Clip, () => {
            pass.Cache.Opacity(weight, None).Iter(paint => canvas.SaveLayer(new SKCanvasSaveLayerRec { Paint = paint, Flags = pass.Cache.Precision }));
            canvas.Translate(ring.Frame.Location);
            Elevated(canvas, pass, ring.Layout, SKRect.Create(ring.Frame.Size), Shadows(ring.Style), []);
            return unit;
        });

    // --- [CONTENT]

    private static Unit Glyphed(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, Icon icon)
        => icon switch {
            Icon.Art art => pass.Cache.Art(layout, art).Map(media => (Media: media, Fitted: media.Fitted(layout.ContentBox))).Iter(held => held.Media.Draw(canvas,
                SKRect.Create(context.Pen(layout.Style).Snapped(held.Fitted.Location), held.Fitted.Size), pass.Cache.Tint(held.Media, art,
                    () => context.Color(layout.Style.Text, layout)))),
            Icon.Outlined { Shape: var shape } => Outline.Keyed(pass.Cache.Outlines, OutlineKey.Of(shape, layout, SKRect.Create(layout.Frame.Size), 0f)).ToOption()
                .Iter(outline => context.Color(layout.Style.Text, layout).Iter(color => outline.Draw(canvas, pass.Cache.Solid(color, layout.Style.Cascaded.Blend)))),
        };

    private static Unit Drafted(SKCanvas canvas, PaintPass pass, LayoutNode.Text text, PaintContext context, TextSelection draft) {
        (Passage passage, Inking inking) = Typesetting.Composed(pass.Painting.Shaping, text.Inner, text.Written with { Spans = [draft.Text] }, Some(draft),
            text.Cascade.Theme.Host.Format.Culture);
        Typeset set = new Paragraph(passage).At(text.Typeset.Width);
        return context.Color(text.Style.Text, text).IfSome(color => {
            Typesetting.Paint(canvas, set, inking, text.Origin, pass.Cache.Raster, color, pass.Cache.Blobs);
            draft.Caret.Map(set.Caret).Iter(caret => canvas.DrawLine(text.Origin.X + caret.Left, text.Origin.Y + caret.Top, text.Origin.X + caret.Left,
                text.Origin.Y + caret.Bottom, pass.Cache.Solid(color, None)));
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
        SKRect device = context.Device.MapRect(target);
        SKSamplingOptions sampling = image.Rules.Rendering.Sampling(MathF.Min(device.Width / source.Width, device.Height / source.Height));
        using SKAutoCanvasRestore restore = new(canvas);
        canvas.ClipRect(layout.ContentBox, antialias: true);
        return image.Rules.Scale.Match(
            Some: scale => pass.Cache.Valued.GetOrAdd((layout, source, target, sampling), () => Marks.Valued(layout, scale, source, target,
                sampling)).Iter(paint => canvas.DrawRect(target, paint)),
            None: () => fun(() => canvas.DrawImage(source, target, sampling,
                pass.Cache.Solid(Some(source).Filter(static held => held.IsAlphaOnly).Bind(_ => context.Lead(layout)).IfNone(SKColors.Black), layout.Style.Cascaded.Blend)))());
    }
}

internal sealed class Leaf(LayoutNode layout, PaintPass pass, PaintContext context) : SKDrawable {
    internal Atom<(PaintPass Pass, PaintContext Context)> Drawn { get; } = Atom((Pass: pass, Context: context));

    private Option<Tweened> Tween => Drawn.Value.Pass.Painting.Tweens.Find(layout.Path);

    internal Leaf Moved(PaintContext moved) {
        Drawn.Swap(held => held with { Context = moved });
        return this;
    }

    protected override void OnDraw(SKCanvas canvas) => Painter.DrawLive(canvas, Drawn.Value.Pass, layout, Drawn.Value.Context, Tween);

    protected override SKRect OnGetBounds() {
        Option<Tweened> tween = Tween;
        SKRect reach = layout.LocalSubtreeBounds;
        SKRect turned = Painter.Turn(layout, tween).Map(matrix => matrix.MapRect(reach)).IfNone(reach);
        return SKRect.Union(SKRect.Union(reach, turned), tween.Map(held => NodePlace.Absolute(turned, held.Shift)).IfNone(turned));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Fills {
    extension(LayoutNode parent) {
        internal Seq<LayoutNode> PaintOrder
            => (parent.View.Style.Role.IsSome && parent.Style.Cascaded.Reverse)
                || (parent.View is View.List list && list.Rows.Is(StyleRole.Sheet))
                || (parent.Children.Count > 1 && parent.Children.ForAll(static child => child.View.Style.Role.Exists(static role => role.Is(StyleRole.Sheet))))
                ? parent.Children.Rev() : parent.Children;
    }

    internal static Option<Action<SKCanvas>> Fill(FillContext held, Material material, Outline shape)
        => material switch {
            Material.Solid solid => held.Color(solid.Color).Map<Action<SKCanvas>>(color => canvas => shape.Draw(canvas, held.Pass.Cache.Solid(color, held.Blend))),
            Material.Hatch hatch => Brushed(held, hatch, 0f, () => held.Color(hatch.Color).Map(color => hatch.Lined(color, held.Blend)))
                .Map(paint => Clipped(shape, canvas => shape.Draw(canvas, paint))),
            Material.Skin skin => Brushed(held, skin, 0f, () => new SKPaint { IsAntialias = true, Blender = held.Blend.ValueUnsafe() })
                .Map(paint => Clipped(shape, canvas => canvas.DrawImageNinePatch(skin.Source, skin.Center, held.Frame, SKFilterMode.Linear, paint))),
            Material.Drawn { Inputs: { Timed: false, Pointing: false } } drawn => Shaded(held, drawn, shape, held.Context.Scale, dither: false,
                () => drawn.Shader((held with { Frame = SKRect.Create(held.Frame.Size) }).Target).Bind(shader => held.Pass.Cache.Rastered(shader, held.Frame, held.Context.Scale))),
            Material.Gradient gradient => Shaded(held, gradient, shape, 0f, dither: true, () => gradient.Shader(held.Target)),
            Material.Drawn or Material.Noise or Material.Image or Material.Art => Shaded(held, material, shape, 0f, dither: false, () => material.Shader(held.Target)),
        };

    private static Option<Action<SKCanvas>> Shaded(FillContext held, Material material, Outline shape, float scale, bool dither, Func<Option<SKShader>> shader)
        => Brushed(held, material, scale, () => shader().Map(made => made.Using(owned => new SKPaint {
            IsAntialias = true, Shader = owned, IsDither = dither,
            Blender = held.Blend.ValueUnsafe(),
        })))
            .Map<Action<SKCanvas>>(paint => canvas => shape.Draw(canvas, paint));

    private static Option<SKPaint> Brushed(FillContext held, Material material, float scale, Func<Option<SKPaint>> brush)
        => held.Pass.Cache.Brushes.GetOrAdd(held.Key(scale, material.Inputs), brush);

    private static Action<SKCanvas> Clipped(Outline shape, Action<SKCanvas> draw)
        => canvas => {
            using SKAutoCanvasRestore restore = new(canvas);
            shape.Clip(canvas, SKClipOperation.Intersect);
            draw(canvas);
        };
}
