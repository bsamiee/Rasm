using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Rendering;

// --- [MODELS] --------------------------------------------------------------------------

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
            Icon.Outlined => Option<SKPicture>.None,
        }) {
            Corners = Layout.Corners, Clock = Pass.Clock, Pointer = Pass.PointerAt(Layout),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Fills {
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
        => Brushed(held, material, scale, () => shader().Map(made => made.Using(owned => new SKPaint { IsAntialias = true, Shader = owned, IsDither = dither, Blender = held.Blend.ValueUnsafe() })))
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
