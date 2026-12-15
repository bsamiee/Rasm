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
            Material.Hatch => Brushed(held, material).Map(paint => Clipped(shape, canvas => shape.Draw(canvas, paint))),
            Material.Skin skin => Brushed(held, material).Map(paint => Clipped(shape, canvas => canvas.DrawImageNinePatch(skin.Source, skin.Center, held.Frame, SKFilterMode.Linear, paint))),
            Material.Gradient or Material.Drawn or Material.Noise or Material.Image or Material.Art => Brushed(held, material).Map<Action<SKCanvas>>(paint => canvas => shape.Draw(canvas, paint)),
        };

    private static Option<SKPaint> Brushed(FillContext held, Material material)
        => held.Pass.Cache.Brushes.GetOrAdd(held.Key(material switch {
            Material.Drawn { Inputs: { Timed: false, Pointing: false } } => held.Context.Scale,
            Material.Drawn or Material.Solid or Material.Gradient or Material.Hatch or Material.Skin or Material.Noise or Material.Image or Material.Art => 0f,
        }, material.Inputs), () => Brush(held, material));

    private static Option<SKPaint> Brush(FillContext held, Material material)
        => material switch {
            Material.Drawn { Inputs: { Timed: false, Pointing: false } } drawn
                => drawn.Shader((held with { Frame = SKRect.Create(held.Frame.Size) }).Target).Bind(shader => held.Pass.Cache.Rastered(shader, held.Frame, held.Context.Scale)).Map(shader => Shaded(held, drawn, shader)),
            Material.Hatch hatch => held.Color(hatch.Color).Map(color => hatch.Lined(color, held.Blend)),
            Material.Skin => Some(new SKPaint { IsAntialias = true, Blender = held.Blend.ValueUnsafe() }),
            Material.Drawn or Material.Solid or Material.Gradient or Material.Noise or Material.Image or Material.Art => material.Shader(held.Target).Map(shader => Shaded(held, material, shader)),
        };

    private static SKPaint Shaded(FillContext held, Material material, SKShader shader)
        => shader.Using(owned => new SKPaint {
            IsAntialias = true,
            Shader = owned,
            IsDither = material switch {
                Material.Gradient => true,
                Material.Solid or Material.Drawn or Material.Hatch or Material.Skin or Material.Noise or Material.Image or Material.Art => false,
            },
            Blender = held.Blend.ValueUnsafe(),
        });

    private static Action<SKCanvas> Clipped(Outline shape, Action<SKCanvas> draw)
        => canvas => {
            using SKAutoCanvasRestore restore = new(canvas);
            shape.Clip(canvas, SKClipOperation.Intersect);
            draw(canvas);
        };
}
