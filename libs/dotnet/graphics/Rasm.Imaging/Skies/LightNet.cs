using System.ComponentModel;
using System.Drawing;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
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
        => Some<EffectResult>(context.Generated(Thrown(input, context) with { Window = context.Window }).Converted(s_light, context.Encoding));

    private LightNetPicture Thrown(Picture input, EffectContext context) => new(this, input.Converted(context.Encoding, s_light), Clock.At(context).Time.TotalSeconds);
}

[Description("A picture under a net of light. Linear Rec.709")]
public sealed record LightNetPicture(LightNet Settings, Picture Scene, double Time) : PictureGenerator {
    [Description("Size of the whole picture this one is a part of, and the place of its first pixel there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
}
