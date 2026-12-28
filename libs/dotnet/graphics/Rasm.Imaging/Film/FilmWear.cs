using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;
using UnitsNet.Units;
using static UnitsNet.Length;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class FilmMarkShape {
    public static readonly FilmMarkShape Stroke = new(nameof(Stroke));
    public static readonly FilmMarkShape Particle = new(nameof(Particle));
    public static readonly FilmMarkShape Fiber = new(nameof(Fiber));
    public static readonly FilmMarkShape Mold = new(nameof(Mold));
    public static readonly FilmMarkShape Water = new(nameof(Water));
}

public closed record FilmPlace {
    [Description("Scattered over the film and carried by it")] public sealed record Strip : FilmPlace;
    [Description("Scattered in the gate, still while the film passes")] public sealed record Gate : FilmPlace;
    [Description("One mark on one frame, placed from the middle across and along the film")]
    public sealed record Single([property: Range(0, int.MaxValue)] int Frame = 0, UnitsNet.Length Across = default, UnitsNet.Length Along = default) : FilmPlace;
}

public sealed record FilmMarks(
    FilmMarkShape Shape,
    [property: Description("Marks on a square centimeter of film")][property: Range(0d, 1e4d)] float Density,
    [property: Description("Median length or diameter")][property: Range(1e-6d, 10d)] UnitsNet.Length Size) {
    [Description("Width of a stroke, a fiber, a hypha or the rim of a stain")][Range(5e-7d, 5e-2d)] public UnitsNet.Length Width { get; init; } = FromMicrometers(10);
    public FilmPlace Place { get; init; } = new FilmPlace.Strip();
    [Description("Deviation of the logarithm of size")][Range(0d, 1.5d)] public float SizeSpread { get; init; } = 0.6f;
    [Description("Share of the film between bursts of marks, 0 spreads them evenly")][Range(0d, 1d)] public float Gathering { get; init; }
    [Range(1e-4d, 10d)] public UnitsNet.Length Burst { get; init; } = FromMillimeters(9);
    [Description("Direction against the travel of the film")][Range(-double.Pi, double.Pi)] public Angle Angle { get; init; }
    [Range(0d, double.Pi)] public Angle AngleSpread { get; init; } = Angle.FromDegrees(180);
    [Description("Turn from one end to the other")][Range(0d, 12d)] public Angle Curl { get; init; }
    [Description("Depth cut from the surface into the emulsion")][Range(0d, 1e-2d)] public UnitsNet.Length Depth { get; init; }
    [Description("Share of the depth that varies")][Range(0d, 1d)] public float DepthSpread { get; init; }
    [Description("Density of the matter of the mark")][Range(0d, 6d)] public float Opacity { get; init; }
    [Description("Distance of the mark from the plane in focus")][Range(0d, 2e-3d)] public UnitsNet.Length Height { get; init; }
    [Description("Density of the shadow the mark casts, against its own")][Range(0d, 1d)] public float Shadow { get; init; }
    [Description("Share of a stroke's length over which its ends narrow")][Range(0d, 1d)] public float Taper { get; init; }
    [Description("Wander of an edge against its size")][Range(0d, 1d)] public float Roughness { get; init; }
    public int Seed { get; init; }

    internal double Crowd {
        get {
            const double Largest = 2.5d;
            double turned = Shape == FilmMarkShape.Stroke ? double.Sin(double.Min(double.Abs(Angle.Radians) + Largest * AngleSpread.Radians + 0.5d * Curl.Radians, double.Pi / 2d)) : 1d;
            double longest = Size.Centimeters * double.Exp(Largest * SizeSpread);
            double around = 4d * Width.Centimeters;
            return Density * (longest * turned + around) * (longest + around);
        }
    }

    public static FilmMarks Dust { get; } = new(FilmMarkShape.Particle, 25f, FromMicrometers(14)) {
        Roughness = 0.75f, SizeSpread = 0.9f, Gathering = 0.3f, Opacity = 1.6f, Height = FromMicrometers(14), Shadow = 0.25f,
    };
    public static FilmMarks Lint { get; } = new(FilmMarkShape.Fiber, 0.5f, FromMicrometers(700)) {
        Width = FromMicrometers(9), SizeSpread = 0.6f, Gathering = 0.2f, Curl = Angle.FromRadians(4.5), Opacity = 1.7f, Height = FromMicrometers(28), Shadow = 0.3f,
    };
    public static FilmMarks GateHair { get; } = new(FilmMarkShape.Fiber, 0.12f, FromMillimeters(3.2)) {
        Place = new FilmPlace.Gate(), Width = FromMicrometers(34), SizeSpread = 0.5f, Curl = Angle.FromRadians(2.4), Opacity = 2.2f, Height = FromMicrometers(90), Shadow = 0.1f,
    };
    public static FilmMarks Scratches { get; } = new(FilmMarkShape.Stroke, 0.25f, FromMillimeters(26)) {
        Width = FromMicrometers(11), Taper = 0.2f, SizeSpread = 0.9f, Gathering = 0.6f, Burst = FromMillimeters(60), AngleSpread = Angle.FromRadians(0.012), Curl = Angle.FromRadians(0.02),
        Depth = FromMicrometers(6), DepthSpread = 0.95f, Opacity = 0.2f,
    };
    public static FilmMarks Abrasion { get; } = new(FilmMarkShape.Stroke, 14f, FromMillimeters(1.5)) {
        Width = FromMicrometers(7), Taper = 0.2f, SizeSpread = 0.7f, Gathering = 0.7f, Burst = FromMillimeters(5), Angle = Angle.FromRadians(0.25), AngleSpread = Angle.FromRadians(0.35),
        Curl = Angle.FromRadians(0.25), Depth = FromMicrometers(3), DepthSpread = 1f, Opacity = 0.12f,
    };
    public static FilmMarks Cinch { get; } = new(FilmMarkShape.Stroke, 60f, FromMillimeters(2.6)) {
        Width = FromMicrometers(9), Taper = 0.2f, SizeSpread = 0.45f, Gathering = 0.88f, Burst = FromMillimeters(7), Angle = Angle.FromRadians(0.05), AngleSpread = Angle.FromRadians(0.03),
        Depth = FromMicrometers(4), DepthSpread = 0.9f, Opacity = 0.12f,
    };
    public static FilmMarks Chips { get; } = new(FilmMarkShape.Particle, 1.2f, FromMicrometers(60)) {
        Roughness = 0.75f, SizeSpread = 0.8f, Gathering = 0.5f, Burst = FromMillimeters(15), Depth = FromMicrometers(24), DepthSpread = 0.6f,
    };
    public static FilmMarks Mold { get; } = new(FilmMarkShape.Mold, 0.35f, FromMillimeters(4.2)) {
        Width = FromMicrometers(13), SizeSpread = 0.5f, Gathering = 0.5f, Burst = FromMillimeters(12), Depth = FromMicrometers(9), DepthSpread = 0.7f, Opacity = 0.18f,
    };
    public static FilmMarks Water { get; } = new(FilmMarkShape.Water, 0.2f, FromMillimeters(4.2)) {
        Width = FromMicrometers(26), Roughness = 0.45f, Gathering = 0.2f, Burst = FromMillimeters(20), AngleSpread = Angle.FromRadians(0.6), Opacity = 0.3f,
    };
    public static FilmMarks Tear { get; } = new(FilmMarkShape.Stroke, 0f, FromMillimeters(18)) {
        Place = new FilmPlace.Single(Across: FromMillimeters(9)), Width = FromMillimeters(0.42), SizeSpread = 0f, Taper = 1f, Roughness = 0.12f, Angle = Angle.FromRadians(1.4),
        AngleSpread = default, Depth = FromMillimeters(10), Shadow = 0.5f,
    };
    public static FilmMarks Splice { get; } = new(FilmMarkShape.Stroke, 0f, FromMillimeters(100)) {
        Place = new FilmPlace.Single(), Width = FromMillimeters(0.9), SizeSpread = 0f, Angle = Angle.FromDegrees(90), AngleSpread = default, Opacity = 0.25f,
    };
    public static FilmMarks Tape { get; } = Splice with { Width = FromMillimeters(7), Opacity = 0.08f };
}

public sealed record FilmWear(Seq<FilmMarks> Marks) {
    private const int Most = 12;
    private const double Crowded = 128d;

    public static FilmWear Default { get; } = new([FilmMarks.Dust, FilmMarks.Lint, FilmMarks.Scratches, FilmMarks.Abrasion]);
    public static FilmWear Vintage { get; } = Default with { Fading = new(0.28f, 0.06f, 0.14f), Unevenness = 0.02f };
    public static FilmWear Dusty { get; } = new([FilmMarks.Dust with { Density = 70f }, FilmMarks.Lint with { Density = 3f }]);
    public static FilmWear GateHair { get; } = new([FilmMarks.Dust, FilmMarks.GateHair with { Density = 0.6f }]);
    public static FilmWear Damaged { get; } = new([
        FilmMarks.Dust with { Density = 50f }, FilmMarks.Lint with { Density = 2f }, FilmMarks.Scratches with { Density = 1.5f }, FilmMarks.Abrasion, FilmMarks.Cinch,
        FilmMarks.Chips, FilmMarks.Mold, FilmMarks.Water,
    ]) { Fading = new(0.4f, 0.1f, 0.25f), Unevenness = 0.05f };

    [Description("Marks against the ones stated")][Unit(RatioUnit.DecimalFraction), Range(0d, 10d), Usual(0d, 2d)] public float Amount { get; init; } = 1f;
    [Description("Share of the cyan, magenta and yellow dye lost with age")][Unit(RatioUnit.DecimalFraction)] public Vector3 Fading { get; init; }
    [Description("Deviation of density over the film from uneven development")][Range(0d, 1d)] public float Unevenness { get; init; }
    [Range(1e-4d, 1d)] public UnitsNet.Length UnevennessSize { get; init; } = FromMillimeters(9);
    [Description("Blur of matter above the film for each unit of height, the reciprocal of the f-number")][Range(0d, 1d)] public float Defocus { get; init; } = 0.3f;
    [Description("Travel of a shadow across the film for each unit of height")] public Vector2 Lamp { get; init; } = new(0.6f, 0.4f);

    internal Option<FilmWear> OnStrip() => Chosen(static place => place is not FilmPlace.Gate);

    internal Option<FilmWear> InGate() => (this with { Fading = Vector3.Zero, Unevenness = 0f }).Chosen(static place => place is FilmPlace.Gate);

    internal Fin<FilmWear> Admitted()
        => from wear in FilmLimits.Admitted(this)
           from count in Fault.Unless(Marks.Count <= Most, ImagingReason.Miscounted, Marks.Count)
           from marks in Marks.Traverse(static held => FilmLimits.Admitted(held)).As()
           from apart in Fault.Unless(Marks.ForAll(held => held.Crowd * Amount <= Crowded), ImagingReason.Range, Marks.Map(held => held.Crowd * Amount))
           select wear;

    private Option<FilmWear> Chosen(Func<FilmPlace, bool> place)
        => Some(this with { Marks = Amount > 0f ? Marks.Filter(marks => place(marks.Place)).Strict() : [] })
            .Filter(static wear => !wear.Marks.IsEmpty || wear.Fading != Vector3.Zero || wear.Unevenness > 0f);
}

public sealed record FilmDamage(FilmWear Wear, FilmStock Stock, FilmFrame Frame) : IEffect<FilmDamage> {
    public static FilmDamage Default { get; } = new(FilmWear.Default, FilmStock.Vision2383, FilmFrame.Cinema35 with { Gate = FilmGate.Default });
    public static FilmDamage GateHair { get; } = Default with { Wear = FilmWear.GateHair };
    public static FilmDamage Vintage { get; } = Default with { Wear = FilmWear.Vintage };
    public static FilmDamage Damaged { get; } = Default with { Wear = FilmWear.Damaged };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private Seq<FilmWear> Worn => Wear.Cons(Frame.Wear).Filter(static wear => wear.OnStrip().IsSome || wear.InGate().IsSome);

    public bool Idle => Frame.Gate.IsNone && Worn.IsEmpty;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (PixelExtent extent, Point origin) = context.Window.IfNone((context.Extent, default));
        return from frame in Frame.At(Clock.At(context).Held).Admitted()
               from wear in Worn.Traverse(static held => held.Admitted()).As()
               select Some<EffectResult>(context.Encoded(frame.Shown(context.Decoded(input), wear, Stock, extent, origin, context.Stream)));
    }
}

public sealed record FilmFlicker(
    [property: Description("Exposure swing in stops")][property: Usual(0d, 0.5d)] float Depth = 0.03f,
    [property: Description("Flicker changes per second")] float Rate = 12f,
    int Seed = 0) : IEffect<FilmFlicker> {
    private static readonly PixelExtent s_lamp = PixelExtent.Validated(1, 1).ThrowIfFail();

    public static FilmFlicker Default { get; } = new();

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public Octaves Flutter { get; init; } = NoiseBasis.Perlin.Default.Noise.Octaves;

    public bool Idle => Depth is 0f;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Some<EffectResult>(new Picture.Positional(input, new PositionalOperation.FlickerGain(new Picture.Generated(
            s_lamp, new ProceduralField.FlickerStops(Depth, (float)(Clock.At(context).Held.TotalSeconds * Rate), Flutter, context.Seeded(Seed))))));
}
