using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WaveWarp([property: Range(1, int.MaxValue)] int Count = 5, float MinAmplitude = 1f / 7f, float MaxAmplitude = 1f, float Rate = 0f, int Seed = 0)
    : Displacement(WrapMode.Mirror), IEffect<WaveWarp>, IDomains<WaveWarp> {
    public static Seq<DomainRule<WaveWarp>> Domains { get; } = [
        DomainRule.Of(static (WaveWarp state) => state.MaxAmplitude, static _ => Scale.Free with { Usual = Some((0d, 2d)) }),
    ];

    [Description("Exponential decay per short side from the center of the waves")]
    [Range(0f, float.MaxValue)]
    public float Decay { get; init; }

    [Description("Turn of the movement in waves that run in rings, 0 along the spoke and 90 degrees around it. None runs straight waves")]
    public Option<Angle> Ring { get; init; }

    [Description("Radius within which rings move the picture")]
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public WaveProfile Profile { get; init; } = WaveProfile.Sine;
    public ShortSideLength MinWavelength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));
    public ShortSideLength MaxWavelength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(120d));
    public Vector2 Amount { get; init; } = new(0.006f);
    public Angle Direction { get; init; } = Angle.Zero;
    public Angle Spread { get; init; } = Angle.Zero;
    public Angle Phase { get; init; } = Angle.Zero;
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public static WaveWarp Default { get; } = new();
    public static WaveWarp Radial { get; } = new() { Ring = Angle.Zero };
    public static WaveWarp Zigzag { get; } = new() { Ring = Angle.FromDegrees(90) };
    public static WaveWarp Pond { get; } = new() { Ring = Angle.FromDegrees(45) };

    public override bool Idle => Amount == Vector2.Zero || this is { MinAmplitude: 0f, MaxAmplitude: 0f };

    private protected override Option<EffectClock> Moving => Rate is 0f ? None : Some(Clock);

    private protected override int Variation => Seed;

    private protected override Fin<Unit> Admitted
        => Fault.Unless(
            Count >= 1 && float.IsNormal(MinWavelength) && float.IsNormal(MaxWavelength) && Decay is >= 0f and < float.PositiveInfinity
                && TensorPrimitives.IsFiniteAll([MinAmplitude, MaxAmplitude, Amount.X, Amount.Y, Rate, (float)Direction.Radians, (float)Spread.Radians, (float)Phase.Revolutions])
                && Ring.ForAll(turn => float.IsNormal(Radius) && float.IsFinite((float)turn.Radians)),
            ImagingReason.Range, this);
}
