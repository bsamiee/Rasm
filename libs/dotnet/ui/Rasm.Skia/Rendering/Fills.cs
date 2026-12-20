using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Rendering;

internal sealed record FillKey(LayoutNode Layout, int Index, HashMap<StyleState, float> Tones, SKRect Frame, float Headroom, float Clock, Option<SKPoint> Pointer);

internal sealed record FillContext(PaintPass Pass, LayoutNode Layout, PaintContext Context, SKRect Frame, int Index) {
    internal Option<SKColorF> Color(ColorValue value) => Context.Color(value, Layout);

    internal FillKey Key(PaintInputs inputs)
        => new(Layout, Index, Context.Tones, Frame, inputs.RequestsHeadroom ? Pass.Cache.Boundary.Headroom : 0f,
            inputs.Timed || inputs.Arts.Exists(icon => icon switch {
                Icon.Art art => Pass.Art(Layout, art).Exists(static media => media.Animated),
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
        };
}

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
            Material.Hatch hatch => held.Pass.Cache.Brushes.GetOrAdd(held.Pass.Resources, held.Key(hatch.Inputs), () => held.Color(hatch.Color).Map(color => hatch.Lined(color, None))),
            Material.Skin => held.Pass.Cache.Solid(held.Pass.Resources, SKColors.Black, None),
            Material.Gradient or Material.Drawn or Material.Noise or Material.Image or Material.Art
                => held.Pass.Cache.Brushes.GetOrAdd(held.Pass.Resources, held.Key(material.Inputs), () => material.Shader(held.Target).Map(shader => shader.Using(owned => new SKPaint {
                    IsAntialias = true, Shader = owned, IsDither = material is Material.Gradient,
                }))),
        };

    internal static void Draw(SKCanvas canvas, Outline shape, SKRect frame, Material material, SKPaint paint) {
        bool clipped = material is Material.Hatch or Material.Skin;
        using SKAutoCanvasRestore restore = new(canvas, doSave: clipped);
        if (clipped)
            shape.Clip(canvas, SKClipOperation.Intersect);

        if (material is Material.Skin skin)
            canvas.DrawImageNinePatch(skin.Source, skin.Center, frame, SKFilterMode.Linear, paint);
        else
            shape.Draw(canvas, paint);
    }
}
