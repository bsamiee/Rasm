using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Rendering;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FillKey(LayoutNode Layout, Option<RoleStyle> Apart, HashMap<StyleState, float> Tones, SKRect Frame, float Headroom, float Clock, Option<SKPoint> Pointer);

internal sealed record FillContext(PaintPass Pass, LayoutNode Layout, PaintContext Context, SKRect Frame) {
    internal Option<RoleStyle> Apart { get; init; }

    internal PaintTarget Target
        => new(Frame, Color, length => Apart.IfNone(Layout.Style)[length], icon => icon switch {
            Icon.Art art => Pass.ArtFrame(Layout, art),
            Icon.Outlined { Shape: var shape } => Color(Layout.Style.Text).Bind(color => Pass.Cache.Glyph(Pass.Resources, OutlineKey.Glyph(shape, Layout, shape.Grid.Box), color)),
        }) {
            Corners = Layout.Corners,
            Clock = Clock,
            Pointer = Pass.PointerAt(Layout),
            Boundary = Pass.Cache.Boundary,
            ResolvePigment = Pigment,
        };

    internal float Clock => (float)Pass.Time(Layout).TotalSeconds;

    internal Option<SKColorF> Color(ColorValue value) => Apart.Match(Some: style => style.Color(value), None: () => Context.Color(value, Layout));
    internal Option<Unicolour> Pigment(ColorValue value) => Apart.Match(Some: style => style.Pigment(value), None: () => Context.Pigment(value, Layout));

    internal FillKey Key(PaintInputs inputs)
        => new(Layout, Apart, Context.Tones, Frame, inputs.RequestsHeadroom ? Pass.Cache.Boundary.Headroom : 0f,
            inputs.Timed || inputs.Arts.Exists(icon => icon switch {
                Icon.Art art => Pass.Art(Layout, art).Exists(static media => media.Media.Animated),
                Icon.Outlined => false,
            }) ? Clock : 0f,
            inputs.Pointing ? Pass.PointerAt(Layout) : None);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Fills {
    extension(LayoutNode parent) {
        internal bool StacksReversed
            => parent.Style.Cascaded.StacksReversed.Filter(_ => parent.View.Style.Role.IsSome).IfNone(() =>
                (parent.View is View.List list && list.Rows.Is(StyleRole.Sheet))
                || (parent.Children.Count > 1 && parent.Children.ForAll(static child => child.View.Style.Role.Exists(static role => role.Is(StyleRole.Sheet)))));

        internal Seq<LayoutNode> PaintOrder => parent.StacksReversed ? parent.Children.Rev() : parent.Children;
    }

    internal static Seq<(Paint Source, SKPaint Paint)> Layers(FillContext held)
        => held.Layout.Style.Fills.Choose(source => Painted(held, source).Map(paint => (source, paint)));

    internal static Option<SKPaint> Painted(FillContext held, Paint fill, Option<StrokeLine> line = default, float alpha = 1f) {
        return (fill, line.IsSome) switch {
            (Paint.Solid { Color: var ink }, _) => Inked(ink, alpha),
            (Paint.Hatch { Color: var ink, Screening: var screening }, false) => Inked(ink, screening),
            (Paint.NinePatch, false) => held.Pass.Cache.Solid(held.Pass.Resources, SKColors.Black),
            (Paint.Hatch or Paint.NinePatch, true) or (Paint.Gradient or Paint.Effect or Paint.Noise or Paint.Image or Paint.Art, _)
                => held.Pass.Cache.Brushes.GetOrAdd(held.Pass.Resources, (held.Key(fill.Inputs), fill, line, alpha), () => fill.Shader(held.Target).Map(Brushed)),
        };

        Option<SKPaint> Inked(ColorValue ink, float share) => held.Color(ink).Map(color => held.Pass.Cache.Solid(held.Pass.Resources, color.WithAlpha(color.Alpha * share), line: line));

        SKPaint Brushed(SKShader shader) {
            using SKShader owned = shader;
            SKPaint paint = SkiaColors.Tagged(new SKPaint { IsAntialias = true, Shader = owned, IsDither = fill is Paint.Gradient or Paint.Effect }, new SKColorF(0f, 0f, 0f, alpha));
            line.Iter(stroke => stroke.Styled(paint));
            return paint;
        }
    }

    internal static void Draw(SKCanvas canvas, Outline shape, SKRect frame, Paint fill, SKPaint paint) {
        bool clipped = fill is Paint.Hatch or Paint.NinePatch;
        using CanvasScope restore = new(canvas, save: clipped);
        if (clipped)
            canvas.ClipPath(shape.Path, antialias: true);

        _ = fill switch {
            Paint.NinePatch patch => fun(() => patch.Draw(canvas, frame, paint))(),
            Paint.Hatch hatch => hatch.Draw(canvas, frame, paint),
            Paint.Solid or Paint.Gradient or Paint.Effect or Paint.Noise or Paint.Image or Paint.Art => fun(() => canvas.DrawPath(shape.Path, paint))(),
        };
    }

    internal static Unit Stroke(SKCanvas canvas, FillContext held, Stroke stroke, Outline shape, float width, uint ordinal = 0u, float alpha = 1f) {
        StrokeLine line = stroke.Line(width, ordinal, held.Clock);
        return Painted(held, stroke.Paint, line, alpha).Iter(paint => canvas.DrawPath(
            line.Fits ? held.Pass.Cache.Dashes.GetOrAdd(held.Pass.Resources, (shape, line), () => line.Fitted(shape.Path)) : shape.Path, paint));
    }
}

internal static class Icons {
    internal static Unit Draw(SKCanvas canvas, PaintPass pass, LayoutNode layout, Icon icon, SKRect box, Func<Option<SKColorF>> color,
        Func<Shape.Icon, OutlineKey> outline, Func<SKPoint, SKPoint>? snap = null)
        => icon switch {
            Icon.Art art => pass.ArtFrame(layout, art).Iter(frame => DrawArtwork(canvas, frame, box, snap, art.Tinted ? color() : None)),
            Icon.Outlined { Shape: var shape } => (from ink in color()
                                                   from traced in Outline.Keyed(pass.Cache, pass.Resources, outline(shape)).ToOption()
                                                   select (traced, ink))
                .Iter(held => canvas.DrawPath(held.traced.Path, pass.Cache.Solid(pass.Resources, held.ink))),
        };

    private static void DrawArtwork(SKCanvas canvas, SKPicture picture, SKRect box, Func<SKPoint, SKPoint>? snap, Option<SKColorF> tint) {
        SKRect natural = picture.CullRect;
        if (!ImageRules.FinitePositive(natural.Size) || !ImageRules.FinitePositive(box.Size))
            return;

        SKRect fit = ImageFit.Contain.Fitted(box, natural.Size);
        SKMatrix matrix = ImageFit.Mapping(natural, snap is null ? fit : SKRect.Create(snap(fit.Location), fit.Size));
        using SKPaint? tinted = tint.Map(static color => color.Tinting().Using(static filter => new SKPaint { ColorFilter = filter })).ValueUnsafe();
        canvas.DrawPicture(picture, in matrix, tinted);
    }
}
