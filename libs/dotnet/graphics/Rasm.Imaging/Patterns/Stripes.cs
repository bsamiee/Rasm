using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Stripes(
    WaveProfile Profile,
    FieldPlacement Placement,
    ShortSideLength Wavelength,
    [property: Description("Angle folding the stripes into chevrons about the vertical axis of their placement")] Angle Bend,
    [property: Description("Start of the first wave in turns")] float Phase,
    [property: Description("Waves passing per second")] float Speed,
    ColorRamp Colors) : IEffect<Stripes>, IDomains<Stripes> {
    public static Seq<DomainRule<Stripes>> Domains { get; } = [
        DomainRule.Of(static (Stripes state) => state.Wavelength, static _ => Scale.Free with { Usual = Some((0.02d, 0.5d)) }),
    ];

    public static Stripes Default { get; } = new(WaveProfile.Sine, FieldPlacement.Default, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f,
        Ramps.Threshold(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d, 0.4d), Fraction.MinValue, Fraction.MaxValue));

    [Description("Share of a square-wave period occupied by the last ramp color")]
    public Fraction Duty { get; init; } = Fraction.Half;

    [Description("Blend from straight or bent stripes to concentric rings")]
    public Fraction Radial { get; init; }

    public static Stripes Rings { get; } = Default with { Radial = Fraction.MaxValue };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs
        => Speed switch {
            0f => EffectNeeds.None,
            _ => Clock.Needs,
        };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from span in Fault.Unless(Wavelength > 0f, ImagingReason.Range, Wavelength)
           from colors in RampTable.Levels(Colors, context.Working)
           let time = Clock.At(context).Held.TotalSeconds
           let travel = Speed * time
           let start = Phase % 1f + travel % 1d + double.FusedMultiplyAdd(Speed, time, -travel) % 1d
           select Some(context.Layer(new ProceduralField.Stripes(
               colors, context.Encoding, Profile, context.Frame(Placement), Bend, Wavelength, (float)(start - double.Floor(start)), (float)Duty, (float)Radial)));
}
