using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed partial record SensorCapture : IEffect<SensorCapture> {
    [Description("Time that turns the lamp's flicker and draws new noise for each frame")]
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    [Description("Rendered plane of infrared light, in red. Without one the sensor assumes it from the color")]
    public Option<PlaneRole> InfraredPlane { get; init; }

    [Description("Rendered plane of what a flickering lamp lights. Without one all of the light flickers")]
    public Option<PlaneRole> LampPlane { get; init; }

    private bool Flickers => Flicker.Depth != Vector3.Zero && Flicker.Frequency > UnitsNet.Frequency.Zero;

    public EffectNeeds Needs => (Flickers ? Clock.Needs : Clock.Reseeding) with { Guides = InfraredPlane.ToSeq() + LampPlane.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from infrared in InfraredPlane.Traverse(context.Required).As()
           from lamp in LampPlane.Traverse(context.Required).As()
           let sample = Clock.At(context)
           select Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.Captured(
               Flickers ? this with { Flicker = Flicker with { Start = Flicker.Start + sample.Time } } : this, context.Seeded(Seed, sample.Period), context.Working) {
               Window = context.Window, Infrared = infrared, Lamp = lamp,
           }));

    [Description("Two sensels on every side give a color, and a window starts on a whole sensel. None where a smear reads whole columns, or no whole number of pixels makes a sensel")]
    public Option<EffectReach> Reach(EffectContext context) {
        int rows = Rows is 0 ? int.Clamp((int)double.Round((Height / Sensor.Pitch).ToDouble()), 1, context.Canvas.Height) : Rows;
        return Sensor.Smear is 0f && context.Canvas.Height % rows is 0 && context.Canvas.Width % (context.Canvas.Height / rows) is 0
            ? new EffectReach(2 * (context.Canvas.Height / rows), context.Canvas.Height / rows) : None;
    }
}
