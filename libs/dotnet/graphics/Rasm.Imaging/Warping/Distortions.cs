using System.ComponentModel;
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

public enum PolarUnrolling {
    None,
    [Description("Winds the rows of the picture into rings")] Disc,
    [Description("Unrolls rings of the picture into rows")] Strip,
}

public sealed record RadialWarp([property: Description("Swelling of the middle above 0, pinching below")][property: Range(-1f, 1f)] float Swell = 0f)
    : IEffect<RadialWarp> {
    [Description("Middle as a share of the picture")][Usual(0d, 1d)] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Distance from the middle at which turn and swell end")] public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);

    [Description("Shares of across and down that turn and swell leave alone. One of them whole gives a cylinder in place of a ball")][Usual(0d, 1d)] public Vector2 Held { get; init; }
    [Description("Turn at the middle")][Usual(-double.Tau, double.Tau)] public Angle Turn { get; init; } = Angle.Zero;

    [Description("How far out the turn holds before it dies away, 0 for the same turn up to the radius")][Range(0f, 100f)] public float Falloff { get; init; } = 1f;
    [Description("Arms the turn is gathered into, 0 for none")][Range(0, 1000)] public int Arms { get; init; }
    public Angle ArmAngle { get; init; } = Angle.Zero;
    [Description("Mirror lines through the middle, 0 for none")][Range(0, 1000), Usual(0d, 24d)] public int Mirrors { get; init; }
    public Angle MirrorAngle { get; init; } = Angle.FromDegrees(90);
    [Description("Doublings of size about the middle")][Range(-24f, 24f), Usual(-3d, 3d)] public float Zoom { get; init; }
    [Description("Added to the power of the distance from the middle, and to how often the picture goes around it")][Range(-8f, 8f), Usual(-1d, 3d)] public float Power { get; init; }
    [Description("Turn wound for each factor e of distance")][Range(-100d, 100d), Usual(-double.Pi, double.Pi)] public Angle Spiral { get; init; } = Angle.Zero;
    [Description("Halvings of size from the picture to the copy of itself within it, 0 for none")][Range(0f, 24f), Usual(0d, 6d)] public float Repeat { get; init; }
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
    [Description("The picture within itself, each copy an eighth as large and joined to the next by a spiral")]
    public static RadialWarp Droste { get; } = new() { Repeat = 3f, Spiral = Angle.FromRadians(3d * double.Log(2d) / double.Tau) };

    public bool Idle
        => this is { Mirrors: 0, Zoom: 0f, Power: 0f, Repeat: 0f, Unrolling: PolarUnrolling.None } && Spiral == Angle.Zero
            && ((float)Radius is 0f || (Swell is 0f && Turn == Angle.Zero));

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context)
        => new Warp(new WarpMap.Drawn(this)) {
            Sampler = Wound && Sampler.Across == WrapMode.Mirror ? Sampler with { Across = WrapMode.Periodic } : Sampler,
            Seam = Wound ? (float)Feather.Revolutions : 0f,
        }.In(context);

    private bool Wound => Unrolling is PolarUnrolling.Disc;
}

public sealed record WaveWarp([property: Range(1, 64)] int Count = 5, [property: Usual(0d, 2d)] float MinAmplitude = 1f / 7f, [property: Usual(0d, 2d)] float MaxAmplitude = 1f, [property: Usual(-2d, 2d)] float Rate = 0f, int Seed = 0)
    : IEffect<WaveWarp> {
    [Description("Middle of the waves as a share of the picture")][Usual(0d, 1d)] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Exponential decay per short side from the center of the waves")][Range(0f, float.MaxValue)] public float Decay { get; init; }

    [Description("Turn of the movement in waves that run in rings, 0 along the spoke and 90 degrees around it. None runs straight waves")]
    public Option<Angle> Ring { get; init; }
    [Description("Radius within which rings move the picture")][Range(0d, double.PositiveInfinity, MinimumIsExclusive = true)] public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.5f);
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

public sealed record Ripple([property: Description("When the water is touched, counted from the start of the shot and below 0 for a ring that runs already")] NodaTime.Duration At) {
    [Description("Place of the touch as a share of the picture")][Usual(0d, 1d)] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Short sides a crest pushes the picture outward, below 0 inward")][Range(-1f, 1f), Usual(-0.05d, 0.05d)] public float Amplitude { get; init; } = 0.012f;
    [Description("Distance from crest to crest")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true), Usual(0.01d, 0.2d)]
    public ShortSideLength Wavelength { get; init; } = ShortSideLength.Create(0.05f);
    [Description("Short sides the front travels in a second")][Range(0f, 1e5f), Usual(0d, 2d)] public float Speed { get; init; } = 0.35f;
    [Description("Exponential decay per short side behind the front")][Range(0f, 1e5f), Usual(0d, 20d)] public float Decay { get; init; } = 6f;
}

public sealed record RippleWarp : IEffect<RippleWarp> {
    [Description("Touches of still water, each sending out a ring")] public Seq<Ripple> Touches { get; init; }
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

public sealed record WarpPole(
    [property: Description("Short sides it draws the picture in at its core, below 0 away")][property: Usual(-0.2d, 0.2d)] float Strength = 0f,
    [property: Description("Short sides it turns the picture around itself at its core")][property: Usual(-0.2d, 0.2d)] float Circulation = 0f) {
    [Description("Place as a share of the picture")][Usual(0d, 1d)] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Power of distance by which both fall, 1 as around a line and 2 as around a charge")][Range(0f, 4f), Usual(0.5d, 3d)] public float Exponent { get; init; } = 1f;
    [Description("Radius within which both level off")]
    [Range(0d, double.PositiveInfinity, MinimumIsExclusive = true), Usual(0.02d, 0.3d)]
    public ShortSideLength Core { get; init; } = ShortSideLength.Create(0.1f);
}

public sealed record PoleWarp : IEffect<PoleWarp> {
    [Description("Places that draw the picture in, push it away or turn it around them, all at once")] public Seq<WarpPole> Poles { get; init; }
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static PoleWarp Default { get; } = new() { Poles = [new(0.05f) { Center = new(0.32f, 0.5f) }, new(-0.05f) { Center = new(0.68f, 0.5f) }] };
    public static PoleWarp Whirlpools { get; } = new() { Poles = [new(Circulation: 0.09f) { Center = new(0.32f, 0.44f) }, new(Circulation: -0.09f) { Center = new(0.68f, 0.56f) }] };

    public bool Idle => Poles.ForAll(static pole => pole is { Strength: 0f, Circulation: 0f });

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context) => new Warp(new WarpMap.Drawn(this)) { Sampler = Sampler }.In(context);
}

public sealed record LatticeWarp(
    [property: Description("Points in a row")][property: Range(2, 256), Usual(2d, 12d)] int Columns,
    [property: Description("Points from corner to corner, row by row, each the place of the picture it shows as shares")] Seq<Vector2> Points) : IEffect<LatticeWarp> {
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public static LatticeWarp Default { get; } = Even(4, 4).Moved(5, new(-0.06f, 0.04f)).Moved(10, new(0.06f, 0.04f));

    [Description("Points that lie evenly and leave the picture as it is, to be moved by hand")]
    public static LatticeWarp Even(int columns, int rows)
        => new(columns, [.. from row in Enumerable.Range(0, rows) from column in Enumerable.Range(0, columns) select new Vector2(column / (columns - 1f), row / (rows - 1f))]);

    [Description("One point elsewhere, by its number from the top left and a way in shares of the picture. The picture under it goes the other way")]
    public LatticeWarp Moved(int point, Vector2 way) => this with { Points = Points.Map((held, index) => index == point ? held + way : held).Strict() };

    public bool Idle => Columns > 1 && Points == Even(Columns, Points.Count / Columns).Points;

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context) => new Warp(new WarpMap.Lattice(Columns, Points)) { Sampler = Sampler }.In(context);
}

public sealed record Turbulence(int Seed = 0) : IEffect<Turbulence> {
    public NoiseSource Noise { get; init; } = new(Perlin.Default, ShortSideLength.Create(0.05f), ShortSideLength.Create(0.022f)) { DriftY = 0.35f, Evolution = 0.35f };

    [Description("Horizontal and vertical displacement in short sides")][Usual(0d, 0.05d)] public Vector2 Amount { get; init; } = new(0.008f, 0.007f);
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

public sealed record EdgeCurl(
    [property: Description("Share of the height each edge takes")][property: Range(0f, 0.5f, MinimumIsExclusive = true)] float Band = 0.18f,
    [property: Description("Short sides both edges roll toward the middle")][property: Range(-10f, 10f), Usual(-0.1d, 0.2d)] float Curl = 0.05f,
    [property: Description("Share by which the edges narrow")][property: Range(-1f, 1f), Usual(-0.2d, 0.2d)] float Pinch = 0.015f) : IEffect<EdgeCurl> {
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public static EdgeCurl Default { get; } = new();

    public bool Idle => Curl is 0f && Pinch is 0f;

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context) => new Warp(new WarpMap.Drawn(this)) { Sampler = Sampler }.In(context);
}

public sealed record LiquifyStroke(
    [property: Description("Doublings by which the middle shrinks above 0 and grows below")][property: Range(-16f, 16f)] float Pressure = 0f,
    [property: Description("How early the brush softens toward its rim, 0 for a hard one")][property: Range(0f, 100f)] float Falloff = 2f) {
    [Description("Middle of the way the brush went, as a share of the picture")][Usual(0d, 1d)] public Vector2 Center { get; init; } = new(0.5f);
    [Description("Way the brush moved while it pressed, in short sides")][Usual(-0.5d, 0.5d)] public Vector2 Travel { get; init; }
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(0.2f);
    [Description("Angle the middle turns")] public Angle Turn { get; init; } = Angle.Zero;
    [Description("Share of the strokes before it that the brush takes back")][Range(0f, 1f)] public float Restored { get; init; }
    [Description("Share by which what it touches stands still under the strokes after it, below 0 to let it go again")][Range(-1f, 1f)] public float Frozen { get; init; }
    [Description("Share of its way over which it leaves the picture in place. 0 pushes, 1 turns, grows, restores or freezes along a way")][Range(0f, 1f)] public float Resting { get; init; }

    internal bool Idle => (float)Radius is 0f || (this is { Pressure: 0f, Travel: { X: 0f, Y: 0f }, Restored: 0f, Frozen: 0f } && Turn == Angle.Zero);
}

[Description("Moves that strokes of a brush lay over a picture, in short sides right and down. The picture itself tells its size alone")]
public sealed record Brushwork(Seq<LiquifyStroke> Strokes) : ImageFilter {
    [Description("Whole picture the strokes were laid on, where this is a part of it")] public Option<PixelExtent> Canvas { get; init; }
}

public sealed record Liquify : IEffect<Liquify> {
    [Description("Strokes in the order they were drawn")] public Seq<LiquifyStroke> Strokes { get; init; }
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public static Liquify Default { get; } = new() { Strokes = [new LiquifyStroke { Travel = new Vector2(0.06f, 0f) }] };

    public bool Idle => Strokes.ForAll(static stroke => stroke.Idle);

    public Option<EffectReach> Reach(EffectContext context) => Moving(context).Reach(context);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Moving(context).Result;

    private Warp Moving(EffectContext context)
        => new Warp(new WarpMap.Drawn(this with { Strokes = Strokes.Filter(static stroke => !stroke.Idle) })) { Sampler = Sampler }.In(context);
}
