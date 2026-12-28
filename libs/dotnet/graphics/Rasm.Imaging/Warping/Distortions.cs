using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RadialWarp([property: Range(-1f, 1f)] float Swell = 0f)
    : IEffect<RadialWarp> {
    [Usual(0d, 1d)] public Vector2 Center { get; init; } = new(0.5f);
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);

    [Usual(0d, 1d)] public Vector2 Held { get; init; }
    [Usual(-double.Tau, double.Tau)] public Angle Turn { get; init; } = Angle.Zero;

    [Range(0f, 100f)] public float Falloff { get; init; } = 1f;
    [Range(0, 1000)] public int Arms { get; init; }
    public Angle ArmAngle { get; init; } = Angle.Zero;
    [Range(0, 1000)][Usual(0d, 24d)] public int Mirrors { get; init; }
    public Angle MirrorAngle { get; init; } = Angle.FromDegrees(90);
    [Range(-24f, 24f)][Usual(-3d, 3d)] public float Zoom { get; init; }
    [Range(-8f, 8f)][Usual(-1d, 3d)] public float Power { get; init; }
    [Range(-100d, 100d)][Usual(-double.Pi, double.Pi)] public Angle Spiral { get; init; } = Angle.Zero;
    [Range(0f, 24f)][Usual(0d, 6d)] public float Repeat { get; init; }
    public PolarUnrolling Unrolling { get; init; }
    public Angle Feather { get; init; } = Angle.FromDegrees(12);
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static RadialWarp Default { get; } = new() { Turn = Angle.FromDegrees(60) };
    public static RadialWarp Bulge { get; } = new(0.35f) { Sampler = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp) };
    public static RadialWarp Horizontal { get; } = Bulge with { Held = Vector2.UnitY };
    public static RadialWarp Vertical { get; } = Bulge with { Held = Vector2.UnitX };
    public static RadialWarp Kaleidoscope { get; } = new() { Mirrors = 3 };
    public static RadialWarp PolarCoordinates { get; } = new() { Unrolling = PolarUnrolling.Disc };
    public static RadialWarp PolarToRectangular { get; } = new() { Unrolling = PolarUnrolling.Strip };
    public static RadialWarp Droste { get; } = new() { Repeat = 3f, Spiral = Angle.FromRadians(3d * double.Log(2d) / double.Tau) };

    public bool Idle
        => this is { Mirrors: 0, Zoom: 0f, Power: 0f, Repeat: 0f, Unrolling: PolarUnrolling.None } && Spiral == Angle.Zero
            && ((float)Radius is 0f || (Swell is 0f && Turn == Angle.Zero));

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context)
        => new Warp(new WarpMap.Drawn(this)) {
            Sampler = Wound && Sampler.Across is WrapMode.Mirror ? Sampler with { Across = WrapMode.Periodic } : Sampler,
            Seam = Wound ? (float)Feather.Revolutions : 0f,
        }.In(context);

    private bool Wound => Unrolling is PolarUnrolling.Disc;
}

public sealed record WaveWarp([property: Range(1, 64)] int Count = 5, [property: Usual(0d, 2d)] float MinAmplitude = 1f / 7f, [property: Usual(0d, 2d)] float MaxAmplitude = 1f, [property: Usual(-2d, 2d)] float Rate = 0f, int Seed = 0)
    : IEffect<WaveWarp> {
    [Usual(0d, 1d)] public Vector2 Center { get; init; } = new(0.5f);
    [Range(0f, float.MaxValue)] public float Decay { get; init; }

    public Option<Angle> Ring { get; init; }
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
    public WaveProfile Profile { get; init; } = WaveProfile.Sine;
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public ShortSideLength MinWavelength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(10d));
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public ShortSideLength MaxWavelength { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(120d));
    [Usual(0d, 0.05d)] public Vector2 Amount { get; init; } = new(0.006f);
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

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context)
        => new Warp(new WarpMap.Drawn(this with {
            Phase = Angle.FromRevolutions(double.Ieee754Remainder((double)Phase.Revolutions - Rate * Clock.At(context).Held.TotalSeconds, 1d)),
            Rate = 0f,
        }, context.Seeded(Seed))) { Sampler = Sampler }.In(context);
}

public sealed record Ripple(NodaTime.Duration At) {
    [Usual(0d, 1d)] public Vector2 Center { get; init; } = new(0.5f);
    [Range(-1f, 1f)][Usual(-0.05d, 0.05d)] public float Amplitude { get; init; } = 0.012f;
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)]
    [Usual(0.01d, 0.2d)]
    public ShortSideLength Wavelength { get; init; } = ShortSideLength.Create(0.05f);
    [Range(0f, 1e5f)][Usual(0d, 2d)] public float Speed { get; init; } = 0.35f;
    [Range(0f, 1e5f)][Usual(0d, 20d)] public float Decay { get; init; } = 6f;
}

public sealed record RippleWarp : IEffect<RippleWarp> {
    public Seq<Ripple> Touches { get; init; }
    public EffectClock Clock { get; init; } = EffectClock.Default with { Hold = Hold.MinValue };
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static RippleWarp Default { get; } = new() {
        Touches = [
            new(NodaTime.Duration.FromSeconds(-1d)) { Center = new(0.42f, 0.55f) },
            new(NodaTime.Duration.FromSeconds(-0.4d)) { Center = new(0.68f, 0.36f), Amplitude = 0.008f, Wavelength = ShortSideLength.Create(0.035f) },
        ],
    };

    public bool Idle => Touches.ForAll(static touch => touch.Amplitude is 0f);

    public EffectNeeds Needs => Idle ? EffectNeeds.None : Clock.Needs;

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context) {
        double now = Clock.At(context).Held.TotalSeconds;
        Seq<Ripple> running = Touches.Filter(touch => touch.Amplitude is not 0f && touch.At.TotalSeconds < now).Strict();
        return running.IsEmpty ? Warp.Unmoved : new Warp(new WarpMap.Drawn(this with { Touches = running }, Time: now)) { Sampler = Sampler }.In(context);
    }
}

public sealed record PoleWarp : IEffect<PoleWarp> {
    public Seq<WarpPole> Poles { get; init; }
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static PoleWarp Default { get; } = new() { Poles = [new() { Strength = 0.05f, Center = new(0.32f, 0.5f) }, new() { Strength = -0.05f, Center = new(0.68f, 0.5f) }] };
    public static PoleWarp Whirlpools { get; } = new() { Poles = [new() { Circulation = 0.09f, Center = new(0.32f, 0.44f) }, new() { Circulation = -0.09f, Center = new(0.68f, 0.56f) }] };

    public bool Idle => Poles.ForAll(static pole => pole is { Strength: 0f, Circulation: 0f });

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context) => new Warp(new WarpMap.Drawn(this)) { Sampler = Sampler }.In(context);
}

public sealed record LatticeWarp(
    [property: Range(2, 256)][property: Usual(2d, 12d)] int Columns,
    Seq<Vector2> Points) : IEffect<LatticeWarp> {
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public static LatticeWarp Default { get; } = Even(4, 4).Moved(5, new(-0.06f, 0.04f)).Moved(10, new(0.06f, 0.04f));

    public static LatticeWarp Even(int columns, int rows)
        => new(columns, [.. from row in Enumerable.Range(0, rows) from column in Enumerable.Range(0, columns) select new Vector2(column / (columns - 1f), row / (rows - 1f))]);

    public LatticeWarp Moved(int point, Vector2 way) => this with { Points = Points.Map((held, index) => index == point ? held + way : held).Strict() };

    public bool Idle => Columns > 1 && Points == Even(Columns, Points.Count / Columns).Points;

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context) => new Warp(new WarpMap.Lattice(Columns, Points)) { Sampler = Sampler }.In(context);
}

public sealed record Turbulence(int Seed = 0) : IEffect<Turbulence> {
    public NoiseSource Noise { get; init; } = new(Perlin.Default, ShortSideLength.Create(0.05f), ShortSideLength.Create(0.022f)) { DriftY = 0.35f, Evolution = 0.35f };

    [Usual(0d, 0.05d)] public Vector2 Amount { get; init; } = new(0.008f, 0.007f);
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

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context)
        => new Warp(new WarpMap.Drawn(this, context.Seeded(Seed), Noise.Animated ? Clock.At(context).Held.TotalSeconds : 0d)) { Sampler = Sampler }.In(context);
}

public sealed partial record EdgeCurl : IEffect<EdgeCurl> {
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public bool Idle => Curl is 0f && Pinch is 0f;

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context) => new Warp(new WarpMap.Drawn(this)) { Sampler = Sampler }.In(context);
}

public sealed partial record LiquifyStroke {
    internal bool Idle => (float)Radius is 0f || (this is { Pressure: 0f, Travel: { X: 0f, Y: 0f }, Restored: 0f, Frozen: 0f } && Turn == Angle.Zero);
}

public sealed record Brushwork(Seq<LiquifyStroke> Strokes) : ImageFilter {
    public Option<PixelExtent> Canvas { get; init; }
}

public sealed record Liquify : IEffect<Liquify> {
    public Seq<LiquifyStroke> Strokes { get; init; }
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public static Liquify Default { get; } = new() { Strokes = [new LiquifyStroke { Travel = new Vector2(0.06f, 0f) }] };

    public bool Idle => Strokes.ForAll(static stroke => stroke.Idle);

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context)
        => new Warp(new WarpMap.Drawn(this with { Strokes = Strokes.Filter(static stroke => !stroke.Idle) })) { Sampler = Sampler }.In(context);
}
