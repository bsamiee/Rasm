using System.ComponentModel;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Values;
using UnitsNet;

namespace Rasm.Imaging.Effects.Patterns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Stripes(
    WaveProfile Profile,
    FieldPlacement Placement,
    ShortSideLength Wavelength,
    [property: Description("Angle folding the stripes into chevrons about the vertical axis of their placement")] Angle Bend,
    [property: Description("Start of the first wave in turns")] float Phase,
    [property: Description("Waves passing per second")] float Speed,
    ColorRamp Colors,
    GeneratedLayer Layer) : IEffect<Stripes> {
    public static Stripes Default { get; } =
        new(WaveProfile.Sine, FieldPlacement.Default, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f, Ramps.Grayscale, GeneratedLayer.Default);

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs
        => Speed switch {
            0f => EffectNeeds.None,
            _ => Clock.Needs,
        };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => from colors in RampTable.Levels(Colors, context.Working)
           let time = Clock.At(context).TotalSeconds
           let travel = Speed * time
           let start = Phase % 1f + travel % 1d + double.FusedMultiplyAdd(Speed, time, -travel) % 1d
           select Some(Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Stripes(
               colors, context.Encoding, Profile, Placement.Frame(context.Extent), Bend, Wavelength, (float)(start - double.Floor(start))))));
}
