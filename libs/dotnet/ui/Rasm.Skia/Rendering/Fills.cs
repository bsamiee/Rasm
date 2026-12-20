using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record FillKey(LayoutNode Layout, int Index, HashMap<StyleState, float> Tones, SKRect Frame, float Headroom, float Clock, Option<SKPoint> Pointer);

internal sealed record FillContext(PaintPass Pass, LayoutNode Layout, PaintContext Context, SKRect Frame, int Index) {
    internal Option<SKColorF> Color(ColorValue value) => Context.Color(value, Layout);
    internal Option<Unicolour> Pigment(ColorValue value) => Context.Pigment(value, Layout);

    internal FillKey Key(PaintInputs inputs)
        => new(Layout, Index, Context.Tones, Frame, inputs.RequestsHeadroom ? Pass.Cache.Boundary.Headroom : 0f,
            inputs.Timed || inputs.Arts.Exists(icon => icon switch {
                Icon.Art art => Pass.Art(Layout, art).Exists(static media => media.Media.Animated),
                Icon.Outlined => false,
            }) ? (float)Pass.Time(Layout).TotalSeconds : 0f,
            inputs.Pointing ? Pass.PointerAt(Layout) : None);

    internal PaintTarget Target
        => new(Frame, Color, length => Layout.Style[length], icon => icon switch {
            Icon.Art art => Pass.ArtFrame(Layout, art),
            Icon.Outlined { Shape: var shape } => Color(Layout.Style.Text).Bind(color => Pass.Cache.Glyph(Pass.Resources, OutlineKey.Glyph(shape, Layout, shape.Set.Box), color)),
        }) {
            Corners = Layout.Corners,
            Clock = (float)Pass.Time(Layout).TotalSeconds,
            Pointer = Pass.PointerAt(Layout),
            Boundary = Pass.Cache.Boundary,
            ResolvePigment = Pigment,
        };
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
            Material.Solid solid => held.Color(solid.Color).Map(color => held.Pass.Cache.Solid(held.Pass.Resources, color, None)),
            Material.Hatch hatch => held.Pass.Cache.Brushes.GetOrAdd(held.Pass.Resources, held.Key(hatch.Inputs), () => held.Color(hatch.Color).Map(color => hatch.Lined(color))),
            Material.Skin => held.Pass.Cache.Solid(held.Pass.Resources, SKColors.Black, None),
            Material.Gradient or Material.Drawn or Material.Noise or Material.Image or Material.Art
                => held.Pass.Cache.Brushes.GetOrAdd(held.Pass.Resources, held.Key(material.Inputs), () => material.Shader(held.Target).Map(shader => shader.Using(owned => new SKPaint {
                    IsAntialias = true, Shader = owned, IsDither = material is Material.Gradient or Material.Drawn,
                }))),
        };

    internal static void Draw(SKCanvas canvas, Outline shape, SKRect frame, Material material, SKPaint paint) {
        bool clipped = material is Material.Hatch or Material.Skin;
        using CanvasScope restore = new(canvas, save: clipped);
        if (clipped)
            shape.Clip(canvas, SKClipOperation.Intersect);

        if (material is Material.Skin skin) {
            skin.Draw(canvas, frame, paint);
            return;
        }

        shape.Draw(canvas, paint);
    }
}

internal static class Icons {
    internal static Unit Draw(SKCanvas canvas, PaintPass pass, LayoutNode layout, Icon icon, SKRect box, Func<Option<SKColorF>> color,
        Func<Shape.Icon, OutlineKey> outline, Func<SKPoint, SKPoint>? snap = null)
        => icon switch {
            Icon.Art art => pass.ArtFrame(layout, art)
                .Iter(frame => DrawArtwork(canvas, frame, box, snap, pass.Cache.Tint(pass.Resources, art, color))),
            Icon.Outlined { Shape: var shape } => (from ink in color()
                                                   from traced in Outline.Keyed(pass.Cache, pass.Resources, outline(shape))
                                                   select (traced, ink))
                .Iter(held => held.traced.Draw(canvas, pass.Cache.Solid(pass.Resources, held.ink, None))),
        };

    private static void DrawArtwork(SKCanvas canvas, SKPicture picture, SKRect box, Func<SKPoint, SKPoint>? snap, Option<SKPaint> tint) {
        SKRect natural = picture.CullRect;
        if (!ImageRules.FinitePositive(natural.Size) || !ImageRules.FinitePositive(box.Size))
            return;

        SKRect fit = ImageFit.Contain.Fitted(box, natural.Size);
        SKRect target = snap is null ? fit : SKRect.Create(snap(fit.Location), fit.Size);
        SKMatrix matrix = ImageFit.Mapping(natural, target);
        canvas.DrawPicture(picture, in matrix, tint.ValueUnsafe());
    }
}
