using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Rendering;

public sealed class Painter(PaintDevice device, SKImageInfo target, SKSurfaceProperties properties) : IDisposable {

    // --- [STATE]

    private const int StaticSubtreeThreshold = 8;
    private static readonly SKPaint s_clearPaint = new() { IsAntialias = true, BlendMode = SKBlendMode.Clear };
    private static readonly ColorValue s_ground = new ColorValue.Ground();
    private static readonly ColorValue s_mark = new ColorValue.Ink(Ink.Mark);

    private readonly PaintCache _cache = new(device, target, properties);
    private readonly Lock _drawGate = new();

    public IO<Unit> Draw(SKCanvas canvas, Painting painting, Seq<SKRect> damage, Option<(SKImage Image, SKRect Frame)> backdrop = default, bool nativeBackdrop = false)
        => DrawRetained(canvas, painting, damage, backdrop, nativeBackdrop).Map(static lease => lease.Using(static _ => unit));

    public IO<ResourceLease> DrawRetained(SKCanvas canvas, Painting painting, Seq<SKRect> damage, Option<(SKImage Image, SKRect Frame)> backdrop = default, bool nativeBackdrop = false)
        => IO.lift(() => Retaining(resources => Damaged(resources, canvas, painting, damage, backdrop.Match(
            Some: static held => Some((Image: Some(held.Image), held.Frame)),
            None: () => nativeBackdrop ? None : Some((Image: Option<SKImage>.None, Frame: painting.Bounds))))));

    public IO<Unit> Composite(SKCanvas canvas, Painting painting, float opacity, bool nativeBackdrop)
        => CompositeRetained(canvas, painting, opacity, nativeBackdrop).Map(static lease => lease.Using(static _ => unit));

    public IO<ResourceLease> CompositeRetained(SKCanvas canvas, Painting painting, float opacity, bool nativeBackdrop)
        => IO.lift(() => Retaining(resources => float.Clamp(opacity, 0f, 1f) switch {
            > 0f and var alpha => CompositePane(resources, canvas, painting, alpha, nativeBackdrop),
            _ => unit,
        }));

    private Fin<Unit> CompositePane(ResourceLease resources, SKCanvas canvas, Painting painting, float alpha, bool nativeBackdrop) {
        using SKAutoCanvasRestore restored = new(canvas);
        _cache.ConfigureHeadroom(painting.Root.Cascade.Theme.Host.Headroom);
        _cache.Group(resources, canvas, painting.Bounds, alpha, isolate: painting.Blends);
        return Painted(canvas, _cache, resources, painting, nativeBackdrop ? None : Some((Option<SKImage>.None, painting.Bounds)));
    }

    private Fin<ResourceLease> Retaining(Func<ResourceLease, Fin<Unit>> draw) {
        lock (_drawGate) {
            _cache.RequireLive();
            return Try.lift(Completed).Run();
        }

        ResourceLease Completed() {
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

    internal static Fin<Unit> Painted(SKCanvas canvas, PaintCache cache, ResourceLease resources, Painting painting, Option<(Option<SKImage> Image, SKRect Frame)> backdrop = default)
        => cache.Retain(resources, painting, canvas.TotalMatrix.MapRadius(1f))
            .Map(assets => Drawn(canvas, new PaintPass(cache, resources, painting, assets) { Backdrop = backdrop.Map(held => (held.Image, held.Frame, canvas.TotalMatrix)) }));

    private Fin<Unit> Damaged(ResourceLease resources, SKCanvas canvas, Painting painting, Seq<SKRect> damage, Option<(Option<SKImage> Image, SKRect Frame)> backdrop) {
        using SKAutoCanvasRestore restore = new(canvas);
        _ = damage.IsEmpty ? unit : Clipped(canvas, canvas.TotalMatrix, damage);
        canvas.Clear(SKColors.Transparent);
        return Painted(canvas, _cache, resources, painting, backdrop);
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
            return DrawLive(canvas, pass, left.Last, (pass.Context(canvas.TotalMatrix) with { Plot = left.Place.Plot }).Translated(left.At), Some(left.Opacity));
        }));
        return pass.Painting.Ring.Iter(ring => FocusRing(canvas, pass, ring.Node, ring.Weight));
    }

    private static Unit Grounded(SKCanvas canvas, PaintPass pass, LayoutNode root)
        => (from tint in root.Style.Color(s_ground)
            where !root.HasBackground && (root.View.Style.Role.IsNone || root.Style.Cascaded.Fills.IsNone)
            from shape in pass.Outlined(root, root.Frame, 0f)
            select (Shape: shape, Tint: tint)).Iter(held => held.Shape.Draw(canvas, pass.Cache.Solid(pass.Resources, held.Tint, None)));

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
        layout.Transform.Iter(turn => canvas.Concat(in turn));
        return pass.Painting.InFlight.Contains(layout.Path) ? unit : DrawLive(canvas, pass, layout, context.Translated(at));
    }

    private static Unit DrawLive(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, Option<float> opacity = default) {
        float alpha = opacity.IfNone(layout.Alpha);
        bool canCull = !pass.Moving.Contains(layout.Path) && layout.View is not (View.Mark or View.Plotted) && !layout.HasTrait(NodeTrait.Hosting);
        return (alpha > 0f, canCull, pass.RecordingDevice.IsSome) switch {
            (false, _, _) => unit,
            (true, true, _) when canvas.QuickReject(layout.LocalSubtreeBounds) => unit,
            (true, _, false) when opacity.IsNone && context.Tones.IsEmpty && context.Plot.IsNone && IsStaticSubtree(pass, layout)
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
        SKPicture picture = pass.Cache.SubtreePictures.GetOrAdd(pass.Resources, key, () => PaintCache.Recorded(
            layout.LocalSubtreeBounds,
            recorded => DrawSelf(recorded, pass with { RecordingDevice = positioned.Device }, layout, positioned, alpha),
            useRTree: true));
        canvas.DrawPicture(picture);
        return unit;
    }

    private static bool IsStaticSubtree(PaintPass pass, LayoutNode root)
        => !root.Children.IsEmpty && root.Preorder.Take(StaticSubtreeThreshold).Count == StaticSubtreeThreshold
            && root.Preorder.ForAll(node => node.View is not (View.Native or View.Image or View.Mark or View.Plotted)
                && node.Style.Backdrop.IsNone && node.Style.Cascaded.Blend.IsNone
                && !node.Style.Inputs.Timed && !node.Style.Inputs.Pointing
                && node.Artwork.ForAll(art => !pass.Art(node, art).Exists(static media => media.Animated))
                && !pass.Painting.InFlight.Contains(node.Path) && !pass.Painting.Tones.ContainsKey(node.Path)
                && !pass.Painting.Shifts.ContainsKey(node.Path) && !pass.Painting.Scrollers.ContainsKey(node.Path)
                && !pass.Painting.Backed.Contains(node.Path) && !pass.Painting.Overlays.ContainsKey(node.Path)
                && pass.Painting.Entering.ForAll(session => session.Field != new Key.Path(node.Path)));

    private static Unit DrawSelf(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, float alpha) {
        SKRect local = SKRect.Create(layout.Frame.Size);
        RoleStyle style = layout.Style;
        Option<SKImageFilter> filter = Optional(new FillContext(pass, layout, context, local, 0)).Filter(_ => !layout.Filters.IsEmpty)
            .Bind(fill => pass.Cache.Filters.GetOrAdd(pass.Resources, fill.Key(style.FilterInputs),
                () => Filter.Chained(layout.Filters, fill.Target, layout.LocalLayerBounds)));
        SKRect layerHint = filter.IsSome ? layout.LocalSubtreeBounds : layout.LocalLayerBounds;
        Option<SKBlender> blend = layout.View.Style.Role.Bind(_ => style.Cascaded.Blend);
        blend.Iter(_ => canvas.ClipRect(layerHint, antialias: true));
        pass.Cache.Group(pass.Resources, canvas, layerHint, alpha, filter, blend);
        layout.View.Behavior.Link.Iter(link => canvas.DrawUrlAnnotation(local, link.AbsoluteUri).Dispose());
        _ = Backdrops.Drawn(canvas, pass, layout, context, local);
        bool geometric = layout.HasBackground && pass.Outlined(layout, local, 0f).Exists(shape => Background(canvas, pass, layout, context, local, shape));
        _ = layout.View.Style.Role.Filter(_ => !geometric && !style.Shadows.IsEmpty).Iter(_ => Cast(canvas, pass, layout, local, layerHint));
        _ = layout switch {
            LayoutNode.Text text => TextInk.Draw(canvas, pass, text, context),
            LayoutNode.Box => layout.View switch {
                View.Native => fun(() => canvas.DrawRect(local, s_clearPaint))(),
                View.Mark mark => context.Plot.Iter(plot => Marks.Mark(canvas, pass, layout, context, mark.Figure, plot)),
                View.Glyph { Icon: var icon } => Icons.Draw(canvas, pass, layout, icon, layout.ContentBox, () => context.Color(style.Text, layout),
                    shape => OutlineKey.Of(shape, layout, local, 0f), context.Pen(style).Snapped),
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
            Plot = layout.Plotted(SKPoint.Empty) || context.Plot,
        };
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
            None: () => pass.Cache.Cast(pass.Resources, shadows).Iter(paint => Layering.Enter(canvas, layerHint, paint, pass.Cache.Precision)));

        Unit Inset() {
            Elevated(canvas, pass, layout, local, inside);
            return pass.Cache.Cast(pass.Resources, outside).Iter(paint => Layering.Enter(canvas, layerHint, paint, pass.Cache.Precision));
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
                    draw(canvas, shape, SKRect.Inflate(frame, held.Shadow.Reach, held.Shadow.Reach), pass.Cache.Shadowed(pass.Resources, held));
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
                .Iter(color => held.Rim.Draw(canvas, pass.Cache.Stroke(pass.Resources, stroke, color, style[StyleLength.Stroke], 0u, (float)pass.Time(layout).TotalSeconds, None)))));
        return geometricShadow;
    }

    // --- [RING]

    private static Unit FocusRing(SKCanvas canvas, PaintPass pass, PlacedNode ring, float weight)
        => Placed(canvas, ring.Place, ring.Place.Clip, () => {
            pass.Cache.Group(pass.Resources, canvas, ring.Frame, weight);
            canvas.Translate(ring.Frame.Location);
            Elevated(canvas, pass, ring.Layout, SKRect.Create(ring.Frame.Size), Shadows(ring.Style));
            return unit;
        });

    // --- [CONTENT]

    private static Unit Pictured(SKCanvas canvas, PaintPass pass, LayoutNode layout, PaintContext context, View.Image image, SKImage source, SKRect target) {
        SKRect full = SKRect.Create(source.Width, source.Height);
        SKRect natural = SKRect.Create(image.Source.Info.Width, image.Source.Info.Height);
        SKRect crop = image.Rules.Source.Filter(static rect => rect is { Width: > 0f, Height: > 0f })
            .Map(ImageFit.Mapping(natural, full).MapRect).IfNone(full);
        (SKImage ready, SKRect readySource, SKSamplingOptions sampling) = pass.Cache.PrepareImage(pass.Resources, image.Source, source, crop, target, context.Device,
            image.Rules.Rendering, resample: image.Rules.Scale.IsNone);
        using SKAutoCanvasRestore restore = new(canvas);
        canvas.ClipRect(layout.ContentBox, antialias: true);
        return image.Rules.Scale.Match(
            Some: scale => pass.Cache.Valued.GetOrAdd(pass.Resources, (layout, ready, readySource, target, sampling), () => Marks.Valued(layout, scale, ready, readySource, target,
                sampling)).Iter(paint => canvas.DrawRect(target, paint)),
            None: () => fun(() => canvas.DrawImage(ready, readySource, target, sampling,
                pass.Cache.Solid(pass.Resources, Some(ready).Filter(static held => held.IsAlphaOnly).Bind(_ => context.Lead(layout)).IfNone(SKColors.Black), None)))());
    }
}
