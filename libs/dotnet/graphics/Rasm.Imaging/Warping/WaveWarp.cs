using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record WaveWarp([property: Range(1, 64)] int Count = 5, float MinAmplitude = 1f / 7f, [property: Usual(0d, 2d)] float MaxAmplitude = 1f, float Rate = 0f, int Seed = 0)
    : IEffect<WaveWarp> {
    [Description("Middle of the waves as a share of the picture")] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Exponential decay per short side from the center of the waves")][Range(0f, float.MaxValue)] public float Decay { get; init; }

    [Description("Turn of the movement in waves that run in rings, 0 along the spoke and 90 degrees around it. None runs straight waves")]
    public Option<Angle> Ring { get; init; }
    [Description("Radius within which rings move the picture")] public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public WaveProfile Profile { get; init; } = WaveProfile.Sine;
    public ShortSideLength MinWavelength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));
    public ShortSideLength MaxWavelength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(120d));
    public Vector2 Amount { get; init; } = new(0.006f);
    public Angle Direction { get; init; } = Angle.Zero;
    public Angle Spread { get; init; } = Angle.Zero;
    public Angle Phase { get; init; } = Angle.Zero;
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public Sampler Sampler { get; init; } = Sampler.Default;

    public static WaveWarp Default { get; } = new();
    public static WaveWarp Radial { get; } = new() { Ring = Angle.Zero };
    public static WaveWarp Zigzag { get; } = new() { Ring = Angle.FromDegrees(90) };
    public static WaveWarp Pond { get; } = new() { Ring = Angle.FromDegrees(45) };

    public bool Idle => Amount == Vector2.Zero || this is { MinAmplitude: 0f, MaxAmplitude: 0f };

    public EffectNeeds Needs => Idle || Rate is 0f ? EffectNeeds.None : Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Fault.Unless(
                Count is >= 1 and <= 64 && float.IsNormal(MinWavelength) && float.IsNormal(MaxWavelength) && Decay is >= 0f and < float.PositiveInfinity
                    && TensorPrimitives.IsFiniteAll([
                        Center.X, Center.Y, MinAmplitude, MaxAmplitude, Amount.X, Amount.Y, Rate, (float)Direction.Radians, (float)Spread.Radians, (float)Phase.Revolutions])
                    && Ring.ForAll(turn => float.IsNormal(Radius) && float.IsFinite((float)turn.Radians)),
                ImagingReason.Range, this)
            .Map(_ => new Warp(new WarpMap.Drawn(this with {
                Phase = Angle.FromRevolutions(double.Ieee754Remainder((double)Phase.Revolutions - Rate * Clock.At(context).Held.TotalSeconds, 1d)),
                Rate = 0f,
            }, context.Seeded(Seed))) { Sampler = Sampler }.Result);
}
