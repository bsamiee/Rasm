using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PolarUnrolling {
    None,
    [Description("Winds the rows of the picture into rings")] Disc,
    [Description("Unrolls rings of the picture into rows")] Strip,
}

public sealed record RadialWarp([property: Description("Swelling of the middle above 0, pinching below")][property: Range(-1f, 1f)] float Swell = 0f)
    : IEffect<RadialWarp> {
    [Description("Middle as a share of the picture")] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Distance from the middle at which turn and swell end")] public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);

    [Description("Shares of across and down that turn and swell leave alone. One of them whole gives a cylinder in place of a ball")] public Vector2 Held { get; init; }
    [Description("Turn at the middle")][Usual(-double.Tau, double.Tau)] public Angle Turn { get; init; } = Angle.Zero;

    [Description("How far out the turn holds before it dies away, 0 for the same turn up to the radius")][Range(0f, 100f)] public float Falloff { get; init; } = 1f;
    [Description("Arms the turn is gathered into, 0 for none")][Range(0, 1000)] public int Arms { get; init; }
    public Angle ArmAngle { get; init; } = Angle.Zero;
    [Description("Mirror lines through the middle, 0 for none")][Range(0, 1000), Usual(0d, 24d)] public int Mirrors { get; init; }
    public Angle MirrorAngle { get; init; } = Angle.FromDegrees(90);
    [Description("Doublings of size about the middle")][Range(-24f, 24f), Usual(-3d, 3d)] public float Zoom { get; init; }
    public PolarUnrolling Unrolling { get; init; }
    [Description("Angle over which the two edges of a wound picture meet")] public Angle Feather { get; init; } = Angle.FromDegrees(12);
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static RadialWarp Default { get; } = new() { Turn = Angle.FromDegrees(60) };
    public static RadialWarp Bulge { get; } = new(0.35f) { Sampler = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp) };
    public static RadialWarp Horizontal { get; } = Bulge with { Held = Vector2.UnitY };
    public static RadialWarp Vertical { get; } = Bulge with { Held = Vector2.UnitX };
    public static RadialWarp Kaleidoscope { get; } = new() { Mirrors = 3 };
    public static RadialWarp PolarCoordinates { get; } = new() { Unrolling = PolarUnrolling.Disc };
    public static RadialWarp PolarToRectangular { get; } = new() { Unrolling = PolarUnrolling.Strip };

    public bool Idle
        => this is { Mirrors: 0, Zoom: 0f, Unrolling: PolarUnrolling.None }
            && ((float)Radius is 0f || (Swell is 0f && Turn == Angle.Zero));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Fault.Unless(
                TensorPrimitives.IsFiniteAll([Center.X, Center.Y, Held.X, Held.Y, (float)Turn.Radians, (float)ArmAngle.Radians, (float)MirrorAngle.Radians, (float)Feather.Revolutions])
                    && Swell is >= -1f and <= 1f && Falloff is >= 0f and <= 100f && Arms is >= 0 and <= 1000 && Mirrors is >= 0 and <= 1000
                    && Zoom is >= -24f and <= 24f,
                ImagingReason.Range, this)
            .Map(_ => new Warp(new WarpMap.Drawn(this)) {
                Sampler = Wound && Sampler.Across == WrapMode.Mirror ? Sampler with { Across = WrapMode.Periodic } : Sampler,
                Seam = Wound ? (float)Feather.Revolutions : 0f,
            }.Result);

    private bool Wound => Unrolling is PolarUnrolling.Disc;
}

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

public sealed record Turbulence(int Seed = 0) : IEffect<Turbulence>, IDomains<Turbulence> {
    public static Seq<DomainRule<Turbulence>> Domains { get; } = [
        DomainRule.Of(static (Turbulence state) => state.Noise.DriftY, static _ => Scale.Free with { Usual = Some((-1d, 1d)) }),
    ];

    public NoiseSource Noise { get; init; } = new(
        NoiseBasis.Perlin.Default, ShortSideLength.Create(0.05f), ShortSideLength.Create(0.022f), DriftX: 0f, DriftY: 0.35f, Evolution: 0.35f);

    [Description("Horizontal and vertical displacement in short sides")] public Vector2 Amount { get; init; } = new(0.008f, 0.007f);
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };

    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public static Turbulence Default { get; } = new();

    public static EffectLook<Turbulence> HeatHaze { get; } = new(nameof(HeatHaze), Default) { Where = CoverageSource.Ramp.Default };

    public static Turbulence Underwater { get; } = new() {
        Amount = new Vector2(1f, 0.85f) * 0.015f,
        Noise = Default.Noise with { ScaleX = ShortSideLength.Create(0.23f), ScaleY = ShortSideLength.Create(0.11f), DriftY = 0.045f, Evolution = 0.24f },
    };

    public static Turbulence OldGlass { get; } = new() {
        Amount = new Vector2(1f, 0.55f) * 0.009f,
        Noise = Default.Noise with { ScaleX = ShortSideLength.Create(0.038f), ScaleY = ShortSideLength.Create(0.21f), DriftY = 0f, Evolution = 0f },
    };

    public bool Idle => Amount == Vector2.Zero;

    public EffectNeeds Needs => !Idle && Noise.Animated ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from noise in Noise.Validated()
           from valid in Fault.Unless(Vector2.AllWhereAllBitsSet(Vector2.IsFinite(Amount)), ImagingReason.Range, Amount)
           select new Warp(new WarpMap.Drawn(this, context.Seeded(Seed), noise.Animated ? Clock.At(context).Held.TotalSeconds : 0d)) { Sampler = Sampler }.Result;
}

public sealed record EdgeCurl(
    [property: Description("Share of the height each edge takes")][property: Range(0f, 0.5f, MinimumIsExclusive = true)] float Band = 0.18f,
    [property: Description("Short sides both edges roll toward the middle")][property: Range(-10f, 10f), Usual(-0.1d, 0.2d)] float Curl = 0.05f,
    [property: Description("Share by which the edges narrow")][property: Range(-1f, 1f), Usual(-0.2d, 0.2d)] float Pinch = 0.015f) : IEffect<EdgeCurl> {
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public static EdgeCurl Default { get; } = new();

    public bool Idle => Curl is 0f && Pinch is 0f;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Fault.Unless(Band is > 0f and <= 0.5f && Curl is >= -10f and <= 10f && Pinch is >= -1f and <= 1f, ImagingReason.Range, this)
            .Map(_ => new Warp(new WarpMap.Drawn(this)) { Sampler = Sampler }.Result);
}

public sealed record BrushStroke(
    [property: Description("Doublings by which the middle shrinks above 0 and grows below")][property: Range(-16f, 16f)] float Pressure = 0f,
    [property: Description("How early the brush softens toward its rim, 0 for a hard one")][property: Range(0f, 100f)] float Falloff = 2f) {
    [Description("Middle of the way the brush went, as a share of the picture")] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Way the brush moved while it pressed, in short sides")] public Vector2 Travel { get; init; }
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.2f);
    [Description("Angle the middle turns")] public Angle Turn { get; init; } = Angle.Zero;

    internal bool Idle => (float)Radius is 0f || (this is { Pressure: 0f, Travel: { X: 0f, Y: 0f } } && Turn == Angle.Zero);

    internal bool IsValid
        => TensorPrimitives.IsFiniteAll([Center.X, Center.Y, Travel.X, Travel.Y, (float)Turn.Radians]) && Pressure is >= -16f and <= 16f && Falloff is >= 0f and <= 100f;
}

public sealed record Liquify : IEffect<Liquify> {
    [Description("Strokes in the order they were drawn")] public Seq<BrushStroke> Strokes { get; init; }
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public static Liquify Default { get; } = new() { Strokes = [new BrushStroke { Travel = new Vector2(0.06f, 0f) }] };

    public bool Idle => Strokes.ForAll(static stroke => stroke.Idle);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Strokes.Filter(static stroke => !stroke.Idle)
            .Traverse(static stroke => Fault.Unless(stroke.IsValid, ImagingReason.Range, stroke).Map(_ => stroke)).As()
            .Map(drawn => new Warp(new WarpMap.Drawn(this with { Strokes = drawn })) { Sampler = Sampler }.Result);
}
