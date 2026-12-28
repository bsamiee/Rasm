using System.ComponentModel;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Light that bright parts of a flat picture shed over the rest of it, with the shadows of what stands in its way, as a neon sign lights the wall it hangs on. Pixels are those of a picture 1080 high")]
public sealed partial record IndirectLight : IEffect<IndirectLight> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    [Description("Places that shed light. None lets every bright one do so")]
    public Option<Coverage> Sources { get; init; }

    [Description("Places that hold light back, as walls drawn over the picture")]
    public Option<Coverage> Walls { get; init; }

    public EffectNeeds Needs => Sources.Map(static held => held.Needs).IfNone(EffectNeeds.None) + Walls.Map(static held => held.Needs).IfNone(EffectNeeds.None);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from sources in Sources.Traverse(held => held.Plane(input, context)).As()
           from walls in Walls.Traverse(held => held.Plane(input, context)).As()
           let pixel = (float)context.Canvas.ShortSide / PixelExtent.Reference.ShortSide
           select Some<EffectResult>(context.Field(new ProceduralField.IndirectLight(
               this with { Reach = float.Max(1f, pixel * Reach), Falloff = Falloff / pixel, Interval = pixel * Interval }, input.Converted(context.Encoding, s_light)) {
               Sources = sources.Flatten(), Walls = walls.Flatten(),
           }).Converted(s_light, context.Encoding));
}
