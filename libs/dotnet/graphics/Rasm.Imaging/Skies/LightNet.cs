using System.ComponentModel;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Net of bright lines that sunlit water throws on what lies near it: the floor of a pool, a seabed seen from above, the ceiling over a canal")]
public sealed partial record LightNet : IEffect<LightNet> {
    private static readonly ColorEncoding s_light = ColorEncoding.Linear(Gamut.StandardRgb);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Speed == UnitsNet.RotationalSpeed.Zero ? EffectNeeds.None : Clock.Needs;

    [Description("A window reads as far around a pixel as the water moves what lies under it")]
    public Option<EffectReach> Reach(EffectContext context) => context.Reads.Bind(reads => reads(Thrown(new Picture.Frame(), context)).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Some<EffectResult>(context.Field(Thrown(input, context) with { Window = context.Window }).Converted(s_light, context.Encoding));

    private ProceduralField.LightNet Thrown(Picture input, EffectContext context) => new(this, input.Converted(context.Encoding, s_light), Clock.At(context).Time.TotalSeconds);
}
