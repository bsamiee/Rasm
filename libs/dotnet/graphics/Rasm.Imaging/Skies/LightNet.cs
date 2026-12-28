using System.Drawing;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Skies;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record LightNet : IEffect<LightNet> {
    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Speed == UnitsNet.RotationalSpeed.Zero ? EffectNeeds.None : Clock.Needs;

    public Option<EffectReach> Reach(EffectContext context) => context.Reach(Thrown(new Picture.Frame(), context));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Some<EffectResult>(context.Generated(Thrown(input, context) with { Window = context.Window }).Converted(ColorEncoding.LinearSrgb, context.Encoding));

    private LightNetPicture Thrown(Picture input, EffectContext context) => new(this, input.Converted(context.Encoding, ColorEncoding.LinearSrgb), Clock.At(context).Time.TotalSeconds);
}

public sealed record LightNetPicture(LightNet Settings, Picture Scene, double Time) : PictureGenerator {
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
}
