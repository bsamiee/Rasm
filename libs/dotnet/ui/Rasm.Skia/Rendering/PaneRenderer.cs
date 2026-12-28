using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Figures;
using Rasm.Skia.Hosting;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Traversals;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PaintDevice {
    public sealed record Raster : PaintDevice;

    public sealed record Ganesh(GRRecordingContext Context) : PaintDevice;

    public sealed record Graphite(SKGraphiteRecorder Recorder) : PaintDevice;
}

public sealed record PaneBackdrop {
    public static PaneBackdrop Empty { get; } = new();

    public Option<(SKImage Picture, SKRect Frame)> Behind { get; init; }
    public Func<BackdropShape, Option<(SKImage Picture, SKRect Frame)>> Drawn { get; init; } = static _ => None;
    public bool Native { get; init; }
}

public sealed class PaneRenderer(PaintDevice device, SKImageInfo target, SKSurfaceProperties properties) : IDisposable {
    private sealed record Extent(bool Still, bool Snaps, int Nodes);

    private const int StaticSubtreeThreshold = 8;
    private static readonly SKPaint s_clearPaint = new() { IsAntialias = true, BlendMode = SKBlendMode.Clear };
    private static readonly ColorValue s_ground = new ColorValue.Ground();
    private static readonly ColorValue s_mark = new ColorValue.Ink(Ink.Mark);
    private static readonly ConditionalWeakTable<LayoutNode, Extent> s_extents = [];

    private readonly PaintCache _cache = new(device, target, properties);
    private readonly Lock _drawGate = new();

    // --- [DRAWING]

    public IO<ResourceLease> Render(SKCanvas canvas, Painting painting, PaneBackdrop backdrop, Option<Seq<SKRect>> damage = default, float opacity = 1f)
        => IO.lift(() => Retaining(resources => float.Clamp(opacity, 0f, 1f) switch {
            > 0f and var alpha => Painted(canvas, _cache, resources, painting, backdrop.Native ? None : Some(backdrop.Behind.Match(
                Some: static held => (Image: Some(held.Picture), held.Frame),
                None: () => (Image: Option<SKImage>.None, Frame: painting.Bounds))), alpha, damage, finished: backdrop.Drawn),
            _ => unit,
        }));

    public IO<ResourceLease> Render(SKCanvas canvas, Seq<PresentedPane> panes, SKRect bounds, Option<SKImage> behind = default)
        => IO.lift(() => Retaining(resources => Painted(canvas, _cache, resources, panes, bounds, behind)));

    private Fin<ResourceLease> Retaining(Func<ResourceLease, Fin<Unit>> draw) {
        lock (_drawGate) {
            _cache.RequireLive();
            return Try.lift(Drawn).Run();
        }

        ResourceLease Drawn() {
            ResourceLease lease = new();
            try {
                draw(lease).ThrowIfFail();
                return lease;
            } catch {
                lease.Dispose();
                throw;
            }
        }
    }

    public void Prefetch(Painting painting, float scale, Action invalidate, Action<Error> faulted, CancellationToken token) {
        ResourceLease lease = painting.Retain();
        EnvIO scope = EnvIO.New(token: token);
        _ = IO.liftAsync(async env => {
            await _cache.PrefetchAsync(painting, scale, invalidate, env.Token).ConfigureAwait(false);
            return unit;
        }).Try().Run().As()
            .Map(result => result.IfFail(error => fun(() => faulted(error))()))
            .Ensuring(IO.lift(Released))
            .Fork().RunSafe(scope)
            .IfFail(error => {
                Released();
                faulted(error);
            });

        void Released() {
            lease.Dispose();
            scope.Dispose();
        }
    }

    // --- [PANES]

    internal static Fin<Unit> Painted(SKCanvas canvas, PaintCache cache, ResourceLease resources, Seq<PresentedPane> panes, SKRect bounds, Option<SKImage> behind,
        float requestScale = 1f)
        => panes.Filter(static pane => pane.Visible).FoldM(unit, (_, pane) => {
            using CanvasScope placed = new(canvas);
            canvas.Translate(SKPoint.Empty - bounds.Location);
            canvas.ClipRect(pane.Clip, antialias: true);
            canvas.Translate(pane.Frame.Location);
            return Painted(canvas, cache, resources, pane.Painting, Some((behind, SKRect.Create(pane.Local(bounds.Location), bounds.Size))),
                float.Clamp(pane.Opacity, 0f, 1f), requestScale: requestScale);
        }).As();

    internal static Fin<Unit> Painted(SKCanvas canvas, PaintCache cache, ResourceLease resources, Painting painting,
        Option<(Option<SKImage> Image, SKRect Frame)> backdrop, float opacity = 1f, Option<Seq<SKRect>> damage = default, float requestScale = 1f,
        Func<BackdropShape, Option<(SKImage Picture, SKRect Frame)>>? finished = null) {
        SKMatrix device = canvas.TotalMatrix;
        SKMatrix requests = requestScale is 1f ? device : device.PostConcat(SKMatrix.CreateScale(requestScale, requestScale));
        return cache.Retain(resources, painting, requests).Map(assets => {
            using CanvasScope restore = new(canvas);
            damage.Match(Some: rects => {
                if (!rects.IsEmpty)
                    Clipped(canvas, device, rects);

                canvas.Clear(SKColors.Transparent);
            }, None: () => {
                LayoutNode root = painting.Root;
                SKRect hint = painting.Shifts.IsEmpty && painting.Leaving.IsEmpty && painting.Overlays.IsEmpty && painting.Ring.IsNone
                    ? root.View.Style.Transform.Fold(painting.Bounds,
                        (bounds, turn) => SKRect.Union(bounds, root.Turned(turn, root.Frame.Location).MapRect(bounds)))
                    : SKRect.Empty;
                cache.Group(resources, canvas, hint, opacity, isolate: painting.Blends);
            });
            return Drawn(canvas, new PaintPass(cache, resources, painting, assets) {
                Backdrop = backdrop.Map(held => (held.Image, held.Frame, device)),
                Finished = finished ?? (static _ => None),
            });
        });
    }

    private static void Clipped(SKCanvas canvas, SKMatrix device, Seq<SKRect> damage) {
        Seq<SKRect> ready = damage.Filter(static rect => ImageRules.FinitePositive(rect.Size) && PaintCache.Finite(rect));
        if (device is not { SkewX: 0f, SkewY: 0f, Persp0: 0f, Persp1: 0f, Persp2: 1f }) {
            using SKPath path = Outline.Built(builder => ready.Iter(rect => builder.AddRect(rect)));
            canvas.ClipPath(path);
            return;
        }

        using SKRegion region = new();
        SKRectI clip = canvas.DeviceClipBounds;
        region.SetRects([.. ready.Map(device.MapRect)
            .Map(rect => PaintCache.Finite(rect)
                ? SKRectI.Ceiling(SKRect.Intersect(rect, clip), outwards: true)
                : clip)
            .Filter(static rect => rect is { Width: > 0, Height: > 0 })]);
        canvas.ClipRegion(region, SKClipOperation.Intersect);
    }

    private static Unit Drawn(SKCanvas canvas, PaintPass pass) {
        return pass.Painting.Held.Match(
            Some: held => {
                if (held.Opacity > 0f) {
                    using CanvasScope faded = new(canvas);
                    pass.Cache.Group(pass.Resources, canvas, SKRect.Empty, held.Opacity);
                    _ = Layered(Content, pass.Painting.Leaving, path => !Kept(held.Nodes, path));
                }

                return Layered(() => held.Nodes.Iter(node => Standing(node.Place, node.Frame.Location, node.Layout, None)), [], path => Kept(held.Nodes, path));
            },
            None: () => Layered(Content, pass.Painting.Leaving, static _ => true));

        static bool Kept(Seq<PlacedNode> nodes, Seq<Key> path) => nodes.Exists(node => path.StartsWith(node.Layout.Path));

        Unit Layered(Func<Unit> body, Seq<Departure> leaving, Func<Seq<Key>, bool> shows) {
            _ = body();
            pass.Painting.Overlays.Values.ToSeq().Filter(held => shows(held.Plot.Layout.Path)).Iter(held => Overlaid(canvas, pass, held.Plot, held.Overlay));
            leaving.Iter(left => Standing(left.Place, left.At, left.Last, Some((float)left.Opacity.At(pass.Painting.Now))));
            return pass.Painting.Ring.Filter(ring => shows(ring.Node.Layout.Path)).Iter(ring => FocusRing(canvas, pass, ring.Node, ring.Weight));
        }

        Unit Content() {
            _ = Grounded(canvas, pass, pass.Painting.Root);
            return DrawNode(canvas, pass, pass.Painting.Root, new PaintContext(canvas.TotalMatrix), SKPoint.Empty);
        }

        Unit Standing(NodePlace place, SKPoint at, LayoutNode layout, Option<float> opacity) => Placed(canvas, place, place.Clip, () => {
            canvas.Translate(at);
            return DrawLive(canvas, pass, layout, new PaintContext(canvas.TotalMatrix) { Plot = place.Plot }.Translated(at), opacity);
        });
    }

    private static Unit Grounded(SKCanvas canvas, PaintPass pass, LayoutNode root)
        => (from tint in root.Style.Color(s_ground)
            where root.Visible && !root.HasBackground && (root.View.Style.Role.IsNone || root.Style.Cascaded.Fills.IsNone)
            from shape in pass.Outlined(root, root.Frame, 0f)
            select (Shape: shape, Tint: tint)).Iter(held => held.Shape.Draw(canvas, pass.Cache.Solid(pass.Resources, held.Tint, None)));

    private static Unit Placed(SKCanvas canvas, NodePlace place, SKRect clip, Func<Unit> draw) {
        using CanvasScope restore = new(canvas);
        canvas.Concat(place.Transform);
        canvas.ClipRect(clip, antialias: true);
        return draw();
    }

    private static Unit Overlaid(SKCanvas canvas, PaintPass pass, PlacedNode plot, LayoutNode overlay)
        => Placed(canvas, plot.Place, plot.Layout.View.Clips(overlay.View) ? SKRect.Intersect(plot.Place.Clip, plot.Frame) : plot.Place.Clip,
            () => DrawNode(canvas, pass, overlay, new PaintContext(canvas.TotalMatrix) { Plot = plot.Place.Plotted(plot.Layout) },
                plot.Frame.Location + pass.Painting.Shifts.Find(overlay.Path).IfNone(SKPoint.Empty)));

    // --- [NODES]

    private static Unit DrawNode(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, SKPoint origin) {
        SKPoint at = origin + layout.Frame.Location;
        using CanvasScope placed = new(canvas);
        canvas.Translate(at);
        layout.Transform.Iter(turn => canvas.Concat(in turn));
        return pass.Painting.InFlight.Contains(layout.Path) ? unit : DrawLive(canvas, pass, layout, context.Translated(at));
    }

    private static Unit DrawLive(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, Option<float> opacity = default) {
        float alpha = opacity.IfNone(layout.Alpha);
        bool canCull = !pass.Moving.Contains(layout.Path) && layout.View is not (View.Mark or View.Plotted) && !layout.HasTrait(NodeTrait.Hosting);
        return (alpha > 0f, canCull, pass.RecordingDevice.IsSome) switch {
            (false, _, _) => unit,
            (true, true, _) when canvas.QuickReject(layout.LocalSubtreeBounds) => unit,
            (true, _, false) when opacity.IsNone && context.Tones.IsEmpty && context.Plot.IsNone
                && ExtentOf(layout) is { Still: true, Nodes: >= StaticSubtreeThreshold } && !pass.Changes(layout.Path)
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
        SKMatrix recording = ExtentOf(layout).Snaps ? positioned.Grid : SKMatrix.Identity;
        SubtreePictureKey key = new(layout, pass.Cache.Boundary.Headroom, recording);
        SKPicture picture = pass.Cache.SubtreePictures.GetOrAdd(pass.Resources, key, () => PaintCache.Recorded(
            layout.LocalSubtreeBounds,
            recorded => {
                using CanvasScope scoped = new(recorded);
                _ = DrawSelf(recorded, pass with { RecordingDevice = recording }, layout, positioned with { Device = recording }, alpha);
            },
            useRTree: true));
        canvas.DrawPicture(picture);
        return unit;
    }

    private static Extent ExtentOf(LayoutNode layout)
        => s_extents.GetValue(layout, static node => node.Children.Map(ExtentOf).Fold(new Extent(
            node is {

                View: not (View.Native or View.Image or View.Mark or View.Plotted), Timed: false,

                Style: { Backdrop.IsNone: true, Cascaded.Blend.IsNone: true, Inputs: { Timed: false, Pointing: false } }
            },
            node.View is View.Glyph { Icon: Icon.Art }, Nodes: 1),
            static (held, inner) => new(held.Still && inner.Still, held.Snaps || inner.Snaps, held.Nodes + inner.Nodes)));

    private static Unit DrawSelf(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, float alpha) {
        SKRect local = SKRect.Create(layout.Frame.Size);
        RoleStyle style = layout.Style;
        Option<(FillKey Key, SKImageFilter Filter)> filter = layout.Filters.Head.Bind(_ => {
            FillContext fill = new(pass, layout, context, local, 0);
            FillKey key = fill.Key(style.FilterInputs);
            return pass.Cache.Filters.GetOrAdd(pass.Resources, key, () => Filter.Chained(layout.Filters, fill.Target, layout.LocalLayerBounds)).Map(built => (key, built));
        });
        Option<SKBlender> blend = layout.View.Style.Role.Bind(_ => style.Cascaded.Blend);
        SKRect layerHint = blend.IsNone && pass.Moving.Contains(layout.Path) ? SKRect.Empty : layout.LocalSubtreeBounds;
        blend.Iter(_ => canvas.ClipRect(layerHint, antialias: true));
        pass.Cache.Group(pass.Resources, canvas, layerHint, alpha, filter, blend);
        layout.View.Behavior.Link.Iter(link => canvas.DrawUrlAnnotation(local, link.AbsoluteUri).Dispose());
        _ = Backdrops.Drawn(canvas, pass, layout, context, local);
        bool geometric = layout.HasBackground && pass.Outlined(layout, local, 0f).Exists(shape => Background(canvas, pass, layout, context, local, shape));
        _ = layout.View.Style.Role.Filter(_ => !geometric && !style.Shadows.IsEmpty).Iter(_ => Cast(canvas, pass, layout, local, layerHint));
        _ = layout switch {
            LayoutNode.Text text => TextInk.Draw(canvas, pass, text, context),
            LayoutNode.Box => layout.View switch {
                View.Native => Clear(canvas, local),
                View.Mark mark => context.Plot.Iter(plot => Marks.Mark(canvas, pass, layout, context, mark.Figure, plot)),
                View.Glyph { Icon: var icon } => Icons.Draw(canvas, pass, layout, icon, layout.ContentBox, () => context.Color(style.Text, layout),
                    shape => OutlineKey.Of(shape, layout, local, 0f), context.Pen(style).Snapped),
                View.Image image => pass.Assets.Frame(pass.Resources, layout, image, pass.Time(layout))
                    .Iter(source => Pictured(canvas, pass, layout, context, image, source, layout.Pictured(image))),
                View.Canvas view => Replayed(canvas, pass, layout, view),
                View.Flex or View.Grid or View.List or View.Scroll or View.Layers or View.Arranged or View.Fitted or View.Overflowing or View.Opening or View.Plotted or View.Text
                    or View.Component => unit,
            },
        };
        return layout.Children.IsEmpty ? unit : Nested(canvas, pass, layout, context, local);
    }

    private static Unit Clear(SKCanvas canvas, SKRect rect) {
        canvas.DrawRect(rect, s_clearPaint);
        return unit;
    }

    private static Unit Nested(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, SKRect local) {
        PaintContext inner = context with { Plot = layout.Plotted(SKPoint.Empty) || context.Plot };
        Option<SKPaint> fade = from scroller in pass.Painting.Scrollers.Find(layout.Path)
                               let length = scroller.Axis.Of(local.Size)
                               where length > 0f && (scroller.Fades.Start > 0f || scroller.Fades.End > 0f)
                               select pass.Cache.FadeMask(pass.Resources, (local.Location, (SKPoint)scroller.Axis.With(local.Location, scroller.Axis.Of(local.Location) + length),
                                   float.Min(scroller.Fades.Start, length / 2f) / length, float.Min(scroller.Fades.End, length / 2f) / length));
        fade.Iter(_ => pass.Cache.Group(pass.Resources, canvas, local, isolate: true));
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
        using CanvasScope clipped = new(canvas, save: clip.IsSome);
        clip.Iter(shape => shape.Clip(canvas, SKClipOperation.Intersect));
        return nodes.Iter(child => DrawNode(canvas, pass, child, inner, context.Snapped(pass.Painting.Shifts.Find(child.Path).IfNone(SKPoint.Empty))));
    }

    // --- [ELEVATION]

    private static void Cast(SKCanvas canvas, PaintPass pass, LayoutNode layout, SKRect local, SKRect layerHint) {
        Seq<(Shadow Shadow, SKColorF Color)> shadows = Shadows(layout.Style);
        (Seq<(Shadow Shadow, SKColorF Color)> inside, Seq<(Shadow Shadow, SKColorF Color)> outside) = shadows.Partition(static held => held.Shadow.Inside);
        bool inset = !inside.IsEmpty && pass.Outlined(layout, local, 0f).IsSome;
        if (inset)
            Elevated(canvas, pass, layout, local, inside);

        pass.Cache.Cast(pass.Resources, inset ? outside : shadows).Iter(paint => pass.Cache.Enter(canvas, layerHint, paint, filtered: true));
    }

    private static Seq<(Shadow Shadow, SKColorF Color)> Shadows(RoleStyle style) => style.Shadows.Choose(shadow => style.Color(shadow.Color).Map(color => (Shadow: shadow, Color: color))).Strict();

    private static void Elevated(SKCanvas canvas, PaintPass pass, LayoutNode layout, SKRect frame, Seq<(Shadow Shadow, SKColorF Color)> stack, Action? paint = null) {
        (Seq<(Shadow Shadow, SKColorF Color)> inside, Seq<(Shadow Shadow, SKColorF Color)> outside) = stack.Partition(static held => held.Shadow.Inside);
        Cast(outside, SKClipOperation.Difference, static shadow => shadow.Spread, static (surface, shape, _, paint) => shape.Draw(surface, paint));
        using (new CanvasScope(canvas, save: paint is not null))
            paint?.Invoke();
        Cast(inside, SKClipOperation.Intersect, static shadow => -shadow.Spread, static (surface, shape, reach, paint) => shape.Inset(surface, reach, paint));

        void Cast(Seq<(Shadow Shadow, SKColorF Color)> shadows, SKClipOperation side, Func<Shadow, float> offset, Action<SKCanvas, Outline, SKRect, SKPaint> draw)
            => shadows.Head.Bind(_ => pass.Outlined(layout, frame, 0f)).Iter(clip => {
                using CanvasScope clipped = new(canvas);
                clip.Clip(canvas, side);
                shadows.Iter(held => pass.Outlined(layout, frame, offset(held.Shadow)).Iter(shape => {
                    using CanvasScope moved = new(canvas);
                    canvas.Translate(held.Shadow.X, held.Shadow.Y);
                    draw(canvas, shape, SKRect.Inflate(frame, held.Shadow.Reach, held.Shadow.Reach),
                        pass.Cache.GlyphPaint(pass.Resources, held.Color, sigma: held.Shadow.Blur));
                }));
            });
    }

    private static Unit FocusRing(SKCanvas canvas, PaintPass pass, PlacedNode ring, float weight)
        => Placed(canvas, ring.Place, ring.Place.Clip, () => {
            RoleStyle style = ring.Style;
            pass.Cache.Group(pass.Resources, canvas, SKRect.Inflate(ring.Frame, style.Overhang, style.Overhang), weight * style.Opacity);
            canvas.Translate(ring.Frame.Location);
            SKRect frame = SKRect.Create(ring.Frame.Size);
            Elevated(canvas, pass, ring.Layout, frame, Shadows(style));
            return style.Strokes.Head.Bind(_ => pass.Outlined(ring.Layout, frame, style.StrokeOffset))
                .Iter(rim => style.Strokes.Iter(stroke => style.Color(stroke.Color)
                    .Iter(color => rim.Draw(canvas, pass.Cache.Stroke(pass.Resources, stroke, color, style[LengthProperty.Stroke],
                        0u, (float)pass.Time(ring.Layout).TotalSeconds, None)))));
        });

    // --- [CONTENT]

    private static Unit Replayed(SKCanvas canvas, PaintPass pass, LayoutNode layout, View.Canvas view) {
        SKRect box = layout.ContentBox;
        if (!ImageRules.FinitePositive(box.Size))
            return unit;

        SKPicture picture = pass.Cache.Drawings.GetOrAdd(pass.Resources, (view.Drawing, box.Size),
            () => PaintCache.Recorded(SKRect.Create(box.Size), recorded => view.Draw(recorded, box.Size)));
        using CanvasScope placed = new(canvas);
        canvas.ClipRect(box, antialias: true);
        canvas.Translate(box.Location);
        canvas.DrawPicture(picture);
        return unit;
    }

    private static Unit Pictured(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, View.Image image, SKImage source, SKRect target) {
        if (!ImageRules.FinitePositive(target.Size) || !PaintCache.Finite(target))
            return unit;

        SKRect crop = image.Rules.SourceCrop(image.Source.Info.Size, source.Info.Size);
        if (crop is not { Width: > 0f, Height: > 0f })
            return unit;

        SKMatrix toDevice = context.Device.PreConcat(ImageFit.Mapping(crop, target));
        (SKImage ready, SKRect readySource, SKSamplingOptions sampling) = pass.Cache.PrepareImage(pass.Resources, source, crop, toDevice, image.Rules.Rendering);
        SKRect content = layout.ContentBox;
        bool clipped = !content.Contains(target);
        using CanvasScope restore = new(canvas, save: clipped);
        if (clipped)
            canvas.ClipRect(content, antialias: true);

        return image.Rules.Scale.Match(
            Some: scale => pass.Cache.Valued.GetOrAdd(pass.Resources, (layout, ready.UniqueId, readySource, target, sampling, context.Tones, pass.Cache.Boundary.PreservesExtendedRange),
                () => Marks.Valued(new FillContext(pass, layout, context, target, 0), scale, ready, readySource, sampling)).Iter(paint => canvas.DrawRect(target, paint)),
            None: () => {
                SKColorF tint = ready.IsAlphaOnly ? context.Lead(layout).IfNone(SKColors.Black) : SKColors.Black;
                canvas.DrawImage(ready, readySource, target, sampling, pass.Cache.Solid(pass.Resources, tint, None));
                return unit;
            });
    }

    private static bool Background(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, SKRect frame, Outline shape) {
        RoleStyle style = layout.Style;
        Seq<(Paint Source, SKPaint Paint)> fills = style.Fills.Map((source, index) =>
            Fills.Painted(new FillContext(pass, layout, context, frame, index), source)
                .Map(paint => (Source: source, Paint: paint))).Somes().Strict();
        bool geometricShadow = !fills.IsEmpty || (!style.Strokes.IsEmpty && layout.Children.IsEmpty && layout.View is not (View.Text or View.Glyph or View.Image or View.Mark or View.Canvas));
        Elevated(canvas, pass, layout, frame, geometricShadow ? Shadows(style) : [], () => {
            if (pass.Backdrop.IsNone && pass.Painting.Backed.ContainsKey(layout.Path))
                shape.Draw(canvas, s_clearPaint);

            fills.Iter(fill => Fills.Draw(canvas, shape, frame, fill.Source, fill.Paint));
        });
        style.Strokes.Head.Bind(_ => pass.Outlined(layout, frame, style.StrokeOffset))
            .Map(rim => (Rim: rim, Bounding: layout.View.Behavior.Interaction.IsSome
                && style.Solid.Bind(value => context.Color(value,
                    layout)).ForAll(solid => solid.Contrast(layout.Cascade.Background) < layout.Cascade.Theme.Theme.ColorScheme.Contrast.Mark)))
            .Iter(held => style.Strokes.Iter(stroke => context.Color(held.Bounding ? s_mark : stroke.Color, layout)
                .Iter(color => held.Rim.Draw(canvas, pass.Cache.Stroke(pass.Resources, stroke, color, style[LengthProperty.Stroke], 0u, (float)pass.Time(layout).TotalSeconds, None)))));
        return geometricShadow;
    }

    // --- [CLEANUP]

    public void Dispose() {
        lock (_drawGate)
            _cache.Dispose();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TextInk {
    internal static Unit Draw(SKCanvas canvas, PaintPass pass, LayoutNode.Text text, PaintContext context)
        => context.Color(text.Style.Text, text).Map(color => pass.Entering(text.Path)
            .Match(Some: session => Drafted(canvas, pass, text, context, color, session.Selection),
                None: () => (text.View.Traced.Bind(static figure => figure is Figure.Label label ? Some(label) : None)
                    .Map(label => Marks.Label(canvas, pass, text, context, label, color))
                    || text.Inking.Outline.Map(width => Outlined(canvas, pass, text, color, width)))
                    .IfNone(() => Paint(canvas, text.Typeset, text.Inking, text.Origin, color, pass.Cache, pass.Resources)))).IfNone(unit);

    private static Unit Drafted(SKCanvas canvas, PaintPass pass, LayoutNode.Text text, PaintContext context, SKColorF color, TextSelection draft) {
        (TextLayout set, Inking inking, TextLayout caretSet) = pass.Cache.Draft(pass.Resources, text, draft);
        _ = Paint(canvas, set, inking, text.Origin, color, pass.Cache, pass.Resources);
        return draft.Caret.Map(index => caretSet.Caret(index, draft.Affinity)).Iter(caret => {
            Pen pen = context.Pen(text.Style);
            SKPaint paint = pass.Cache.Stroke(pass.Resources, new Stroke(text.Style.Text) { Cap = SKStrokeCap.Butt }, color, pen.Stroke, 0u, 0f, None);
            SKRect stem = caret.Primary;
            Line(stem.Left, stem.Top, stem.Left, stem.Bottom);
            caret.Secondary.Iter(secondary => {
                Line(stem.Left, stem.Top, stem.Left + (caret.IsRtl ? -1f : 1f) * stem.Height / 5f, stem.Top);
                Line(secondary.Left, secondary.MidY, secondary.Left, secondary.Bottom);
            });

            void Line(float startX, float startY, float endX, float endY) {
                (SKPoint from, SKPoint to) = pen.Snapped(new(Inside(startX), text.Origin.Y + startY), new(Inside(endX), text.Origin.Y + endY));
                canvas.DrawLine(from, to, paint);
            }

            float Inside(float x) => float.Clamp(text.Origin.X + x, pen.Stroke / 2f, float.Max(pen.Stroke, text.Frame.Width) - pen.Stroke / 2f);
        });
    }

    private static Unit Outlined(SKCanvas canvas, PaintPass pass, LayoutNode.Text text, SKColorF color, float width) {
        using CanvasScope placed = new(canvas);
        canvas.Translate(text.Origin);
        canvas.DrawPath(pass.Cache.TextOutlines.GetOrAdd(pass.Resources, text.Typeset, () => text.Typeset.Outline()),
            pass.Cache.Stroke(pass.Resources, new Stroke(text.Style.Text), color, width, 0u, 0f, None));
        return unit;
    }

    private static Unit Paint(SKCanvas canvas, TextLayout set, Inking inking, SKPoint origin, SKColorF tint, PaintCache cache, ResourceLease resources) {
        using CanvasScope restore = new(canvas);
        canvas.Translate(origin);
        set.Boxes.Iter(held => inking.Of(held.Run).Ground.Iter(ground => canvas.DrawRect(held.Box, cache.Solid(resources, ground, None))));
        inking.Selection.Filter(static selection => selection.Range.Start < selection.Range.End).Iter(selection => {
            SKPaint highlight = cache.Solid(resources, selection.Color, None);
            set.Selection(selection.Range.Start, selection.Range.End).Iter(rect => canvas.DrawRect(rect, highlight));
        });
        if (inking.Plain.Halo.IsSome || inking.Spans.Exists(static ink => ink.Halo.IsSome))
            set.Draw(canvas, SKPoint.Empty, run => inking.Of(run).Halo.Map(halo => cache.GlyphPaint(resources, halo.Color, halo.Width, halo.Blur)).ValueUnsafe(),
                surface: cache.Properties);
        return set.Draw(canvas, SKPoint.Empty, run => cache.Solid(resources, Letters(inking.Of(run)), None),
            run => cache.Solid(resources, inking.Of(run).UnderlineColor.IfNone(() => Letters(inking.Of(run))), None), cache.Properties);

        SKColorF Letters(GlyphInk ink) => ink.InheritsColor ? tint : ink.Color;
    }
}
