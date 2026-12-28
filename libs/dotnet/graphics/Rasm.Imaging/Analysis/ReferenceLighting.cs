using System.Numerics;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.Random;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class Gel {
    public static readonly Gel Warm = new(nameof(Warm), new(1f, 0.78f, 0.5f));
    public static readonly Gel DeepWarm = new(nameof(DeepWarm), new(1f, 0.58f, 0.28f));
    public static readonly Gel Neutral = new(nameof(Neutral), Vector3.One);
    public static readonly Gel Cool = new(nameof(Cool), new(0.6f, 0.72f, 1f));
    public static readonly Gel Sky = new(nameof(Sky), new(0.5f, 0.68f, 1f));
    public static readonly Gel Magenta = new(nameof(Magenta), new(1f, 0.3f, 0.85f));
    public static readonly Gel Cyan = new(nameof(Cyan), new(0.2f, 0.85f, 0.95f));
    public static readonly Gel Pink = new(nameof(Pink), new(1f, 0.45f, 0.7f));
    public static readonly Gel Blue = new(nameof(Blue), new(0.3f, 0.5f, 1f));
    public static readonly Gel Green = new(nameof(Green), new(0.45f, 0.95f, 0.5f));
    public static readonly Gel Fire = new(nameof(Fire), new(1f, 0.5f, 0.2f));
    public static readonly Gel Teal = new(nameof(Teal), new(0.2f, 0.72f, 0.72f));

    public Vector3 Color { get; }
}

public sealed record Highlight(Vector2 Center, float Sharpness, float Intensity, Vector3 Color);

public sealed record ReferenceLighting {
    public float Level { get; init; } = 0.08f;
    public Vector2 Gradient { get; init; }
    public Vector3 Tint { get; init; } = Vector3.One;
    public Seq<Highlight> Highlights { get; init; }
    public float Rim { get; init; }
    public float Vignette { get; init; }
    public float Blinds { get; init; }
    public int Dapples { get; init; }
}

[SmartEnum<string>]
public sealed partial class ReferenceFamily {
    public static readonly ReferenceFamily Sky = new(nameof(Sky));
    public static readonly ReferenceFamily Studio = new(nameof(Studio));
    public static readonly ReferenceFamily Portrait = new(nameof(Portrait));
    public static readonly ReferenceFamily Cinematic = new(nameof(Cinematic));
    public static readonly ReferenceFamily Environment = new(nameof(Environment));
}

[SmartEnum<string>]
public sealed partial class ReferencePreset {
    public static readonly ReferencePreset GoldenHour = new(nameof(GoldenHour), ReferenceFamily.Sky, new() {
        Level = 0.2f, Gradient = new(0.9f, 0.1f), Tint = Gel.Warm.Color, Highlights = [new(new(0.7f, 0.3f), 1.2f, 0.7f, Gel.Warm.Color)],
    });
    public static readonly ReferencePreset Sunrise = new(nameof(Sunrise), ReferenceFamily.Sky, new() {
        Level = 0.16f, Gradient = new(0.5f, 0.2f), Tint = new(1f, 0.7f, 0.45f), Highlights = [new(new(-0.6f, -0.2f), 1.4f, 0.8f, new(1f, 0.65f, 0.4f))],
    });
    public static readonly ReferencePreset Sunset = new(nameof(Sunset), ReferenceFamily.Sky, new() {
        Level = 0.18f, Gradient = new(0.6f, 0f), Tint = Gel.DeepWarm.Color, Highlights = [new(new(0.6f, -0.25f), 1.3f, 0.9f, Gel.DeepWarm.Color)], Vignette = 0.3f,
    });
    public static readonly ReferencePreset BlueHour = new(nameof(BlueHour), ReferenceFamily.Sky, new() { Level = 0.12f, Gradient = new(0f, 0.6f), Tint = Gel.Cool.Color });
    public static readonly ReferencePreset Twilight = new(nameof(Twilight), ReferenceFamily.Sky, new() {
        Level = 0.1f, Gradient = new(0f, 0.5f), Tint = new(0.7f, 0.6f, 1f), Highlights = [new(new(0f, 0.8f), 1f, 0.4f, Gel.Magenta.Color)],
    });
    public static readonly ReferencePreset Midday = new(nameof(Midday), ReferenceFamily.Sky, new() {
        Level = 0.4f, Gradient = new(0f, 0.5f), Tint = Gel.Neutral.Color, Highlights = [new(new(0.1f, 0.8f), 1.4f, 0.6f, Gel.Neutral.Color)],
    });
    public static readonly ReferencePreset HarshNoon = new(nameof(HarshNoon), ReferenceFamily.Sky, new() {
        Level = 0.25f, Highlights = [new(new(0f, 0.85f), 3f, 1.1f, Gel.Neutral.Color)], Vignette = 0.45f,
    });
    public static readonly ReferencePreset Overcast = new(nameof(Overcast), ReferenceFamily.Sky, new() { Level = 0.55f, Gradient = new(0f, 0.25f), Tint = new(0.95f, 0.97f, 1f) });
    public static readonly ReferencePreset FoggyMorning = new(nameof(FoggyMorning), ReferenceFamily.Sky, new() {
        Level = 0.5f, Gradient = new(0f, 0.3f), Tint = new(0.9f, 0.95f, 1f), Vignette = 0.2f,
    });
    public static readonly ReferencePreset NightSky = new(nameof(NightSky), ReferenceFamily.Sky, new() {
        Level = 0.04f, Gradient = new(0f, 0.25f), Tint = Gel.Cool.Color, Highlights = [new(new(0.4f, 0.8f), 6f, 0.5f, new(0.8f, 0.9f, 1f))],
    });
    public static readonly ReferencePreset TopSky = new(nameof(TopSky), ReferenceFamily.Sky, new() { Level = 0.08f, Gradient = new(0f, 0.95f), Tint = new(0.85f, 0.92f, 1f) });
    public static readonly ReferencePreset Softbox = new(nameof(Softbox), ReferenceFamily.Studio, Lit(0.5f, new(0f, 0.4f), 0.6f, 0.5f));
    public static readonly ReferencePreset SoftboxLeft = new(nameof(SoftboxLeft), ReferenceFamily.Studio, Lit(0.18f, new(-0.6f, 0.35f), 0.9f, 0.8f));
    public static readonly ReferencePreset SoftboxRight = new(nameof(SoftboxRight), ReferenceFamily.Studio, Lit(0.18f, new(0.6f, 0.35f), 0.9f, 0.8f));
    public static readonly ReferencePreset BeautyDish = new(nameof(BeautyDish), ReferenceFamily.Studio, Lit(0.2f, new(0f, 0.45f), 1.6f, 0.9f) with { Rim = 0.25f });
    public static readonly ReferencePreset RingLight = new(nameof(RingLight), ReferenceFamily.Studio, Lit(0.18f, Vector2.Zero, 0.8f, 0.7f) with { Rim = 0.7f });
    public static readonly ReferencePreset Clamshell = new(nameof(Clamshell), ReferenceFamily.Studio, new() {
        Level = 0.25f, Highlights = [new(new(0f, 0.6f), 1.2f, 0.7f, Gel.Neutral.Color), new(new(0f, -0.6f), 1.2f, 0.45f, Gel.Neutral.Color)],
    });
    public static readonly ReferencePreset BroadLight = new(nameof(BroadLight), ReferenceFamily.Studio, new() {
        Level = 0.16f, Highlights = [new(new(-0.45f, 0.25f), 1f, 0.85f, new(1f, 0.96f, 0.9f))],
    });
    public static readonly ReferencePreset ShortLight = new(nameof(ShortLight), ReferenceFamily.Studio, new() {
        Level = 0.12f, Highlights = [new(new(0.55f, 0.3f), 1.3f, 0.85f, new(1f, 0.96f, 0.9f))], Vignette = 0.2f,
    });
    public static readonly ReferencePreset HighKey = new(nameof(HighKey), ReferenceFamily.Studio, new() { Level = 0.7f, Highlights = [new(new(0f, 0.5f), 0.7f, 0.4f, Gel.Neutral.Color)] });
    public static readonly ReferencePreset LowKey = new(nameof(LowKey), ReferenceFamily.Studio, new() {
        Level = 0.03f, Highlights = [new(new(0.45f, 0.2f), 2.2f, 1f, new(1f, 0.97f, 0.92f))], Vignette = 0.5f,
    });
    public static readonly ReferencePreset Butterfly = new(nameof(Butterfly), ReferenceFamily.Portrait, new() { Level = 0.2f, Highlights = [new(new(0f, 0.55f), 1.4f, 0.85f, new(1f, 0.95f, 0.9f))] });
    public static readonly ReferencePreset Rembrandt = new(nameof(Rembrandt), ReferenceFamily.Portrait, Lit(0.06f, new(-0.5f, 0.45f), 1.6f, 1.1f, Gel.Warm));
    public static readonly ReferencePreset RembrandtRight = new(nameof(RembrandtRight), ReferenceFamily.Portrait, Lit(0.06f, new(0.5f, 0.45f), 1.6f, 1.1f, Gel.Warm));
    public static readonly ReferencePreset Loop = new(nameof(Loop), ReferenceFamily.Portrait, new() { Level = 0.12f, Highlights = [new(new(0.35f, 0.3f), 1.4f, 0.95f, new(1f, 0.95f, 0.88f))] });
    public static readonly ReferencePreset Split = new(nameof(Split), ReferenceFamily.Portrait, new() {
        Level = 0.05f, Highlights = [new(new(0.85f, 0.1f), 2f, 1.1f, new(1f, 0.97f, 0.92f))], Vignette = 0.35f,
    });
    public static readonly ReferencePreset UnderLight = new(nameof(UnderLight), ReferenceFamily.Portrait, new() { Level = 0.06f, Highlights = [new(new(0f, -0.7f), 1.6f, 1f, new(1f, 0.95f, 0.9f))] });
    public static readonly ReferencePreset HairLight = new(nameof(HairLight), ReferenceFamily.Portrait, Lit(0.1f, new(0f, 0.5f), 1f, 0.5f) with { Rim = 0.9f });
    public static readonly ReferencePreset Noir = new(nameof(Noir), ReferenceFamily.Cinematic, Lit(0.02f, new(-0.8f, 0.35f), 2.4f, 1.2f) with { Blinds = 6f, Vignette = 0.55f });
    public static readonly ReferencePreset TealOrange = new(nameof(TealOrange), ReferenceFamily.Cinematic, new() {
        Level = 0.08f, Highlights = [new(new(0.6f, 0.25f), 1.2f, 0.9f, Gel.DeepWarm.Color), new(new(-0.6f, -0.1f), 1f, 0.6f, Gel.Teal.Color)],
    });
    public static readonly ReferencePreset NeonMagentaCyan = new(nameof(NeonMagentaCyan), ReferenceFamily.Cinematic, new() {
        Level = 0.04f, Highlights = [new(new(-0.55f, 0.3f), 1.2f, 0.9f, Gel.Magenta.Color), new(new(0.55f, -0.1f), 1.2f, 0.9f, Gel.Cyan.Color)],
    });
    public static readonly ReferencePreset NeonBluePink = new(nameof(NeonBluePink), ReferenceFamily.Cinematic, new() {
        Level = 0.04f, Highlights = [new(new(-0.5f, 0f), 1.2f, 0.9f, Gel.Blue.Color), new(new(0.55f, 0.3f), 1.2f, 0.9f, Gel.Pink.Color)],
    });
    public static readonly ReferencePreset Candlelight = new(nameof(Candlelight), ReferenceFamily.Cinematic, Lit(0.05f, new(0f, -0.1f), 1.8f, 1f, Gel.Fire) with { Vignette = 0.5f });
    public static readonly ReferencePreset Firelight = new(nameof(Firelight), ReferenceFamily.Cinematic, new() {
        Level = 0.06f, Gradient = new(0f, -0.1f), Tint = Gel.Fire.Color, Highlights = [new(new(0f, -0.5f), 1f, 0.9f, Gel.Fire.Color)], Vignette = 0.35f,
    });
    public static readonly ReferencePreset Moonlight = new(nameof(Moonlight), ReferenceFamily.Cinematic, Lit(0.05f, new(-0.4f, 0.5f), 1.4f, 0.7f, Gel.Sky) with { Vignette = 0.3f });
    public static readonly ReferencePreset MoonlitWindow = new(nameof(MoonlitWindow), ReferenceFamily.Cinematic, Lit(0.04f, new(0.5f, 0.2f), 1f, 0.8f, Gel.Sky) with { Blinds = 5f, Vignette = 0.35f });
    public static readonly ReferencePreset HorrorUplight = new(nameof(HorrorUplight), ReferenceFamily.Cinematic, Lit(0.04f, new(0f, -0.7f), 1.6f, 1f, Gel.Green) with { Vignette = 0.45f });
    public static readonly ReferencePreset WindowLight = new(nameof(WindowLight), ReferenceFamily.Environment, new() {
        Level = 0.12f, Highlights = [new(new(0.55f, 0.35f), 0.8f, 0.85f, new(1f, 0.98f, 0.92f))],
    });
    public static readonly ReferencePreset WindowBlinds = new(nameof(WindowBlinds), ReferenceFamily.Environment, new() {
        Level = 0.1f, Highlights = [new(new(0.5f, 0.3f), 0.8f, 0.9f, Gel.Warm.Color)], Blinds = 7f,
    });
    public static readonly ReferencePreset ForestDapple = new(nameof(ForestDapple), ReferenceFamily.Environment, new() {
        Level = 0.1f, Gradient = new(0f, 0.3f), Tint = Gel.Green.Color, Dapples = 14,
    });
    public static readonly ReferencePreset Underwater = new(nameof(Underwater), ReferenceFamily.Environment, new() { Level = 0.12f, Gradient = new(0f, 0.4f), Tint = Gel.Teal.Color, Dapples = 12 });
    public static readonly ReferencePreset SnowBounce = new(nameof(SnowBounce), ReferenceFamily.Environment, new() {
        Level = 0.6f, Gradient = new(0f, 0.2f), Tint = new(0.95f, 0.98f, 1f), Highlights = [new(new(0f, -0.5f), 0.8f, 0.3f, Gel.Neutral.Color)],
    });
    public static readonly ReferencePreset Desert = new(nameof(Desert), ReferenceFamily.Environment, new() {
        Level = 0.35f, Gradient = new(0.2f, 0.4f), Tint = new(1f, 0.85f, 0.6f), Highlights = [new(new(0.3f, 0.7f), 1.4f, 0.6f, Gel.Warm.Color)],
    });
    public static readonly ReferencePreset StreetLamp = new(nameof(StreetLamp), ReferenceFamily.Environment, new() {
        Level = 0.03f, Highlights = [new(new(0f, 0.4f), 2f, 1f, new(1f, 0.8f, 0.5f))], Vignette = 0.6f,
    });
    public static readonly ReferencePreset StageSpot = new(nameof(StageSpot), ReferenceFamily.Environment, Lit(0.02f, new(0f, 0.6f), 2.6f, 1.2f) with { Vignette = 0.6f });
    public static readonly ReferencePreset ConcertRgb = new(nameof(ConcertRgb), ReferenceFamily.Environment, new() {
        Level = 0.04f, Highlights = [new(new(-0.6f, 0.4f), 1.4f, 0.8f, Gel.Blue.Color), new(new(0f, 0.5f), 1.4f, 0.8f, Gel.Magenta.Color), new(new(0.6f, 0.4f), 1.4f, 0.8f, Gel.Cyan.Color)],
    });
    public static readonly ReferencePreset SciFiPanel = new(nameof(SciFiPanel), ReferenceFamily.Environment, Lit(0.06f, new(0.5f, 0f), 1f, 0.7f, Gel.Cyan) with { Blinds = 4f, Vignette = 0.3f });

    public ReferenceFamily Family { get; }
    public ReferenceLighting Lighting { get; }

    private static ReferenceLighting Lit(float level, Vector2 center, float sharpness, float intensity, Option<Gel> gel = default)
        => new() { Level = level, Highlights = [new(center, sharpness, intensity, gel.IfNone(Gel.Neutral).Color)] };
}

[SmartEnum<string>]
public sealed partial class ReferenceDistribution {
    private static readonly Seq<(Vector3 Color, Vector2 Slot)> s_vividGels = [
        (new(1.4f, 0.12f, 0.85f), new(-0.62f, 0.18f)), (new(0.15f, 0.75f, 1.35f), new(0.62f, 0.18f)), (new(1.35f, 0.55f, 0.05f), new(0f, 0.58f)),
        (new(0.25f, 1.05f, 0.35f), new(-0.38f, -0.42f)), (new(0.75f, 0.25f, 1.35f), new(0.38f, -0.42f))];
    private static readonly Seq<Seq<Seq<int>>> s_vividSets = [[[0, 1, 3], [0, 1, 4], [0, 2, 4], [1, 2, 4]], [[0, 1, 2, 3], [0, 1, 3, 4], [0, 2, 3, 4]], [[0, 1, 2, 3, 4]]];

    public static readonly ReferenceDistribution Balanced = new(nameof(Balanced), static random => new() {
        Highlights = toSeq(Range(0, random.Count(1, 3))).Map(_ => new Highlight(
            new(random.Uniform(-0.8d, 0.8d), random.Uniform(-0.7d, 0.85d)), random.Uniform(0.7d, 2.4d), random.Uniform(0.5d, 1.1d), random.Pick(toSeq(Gel.Items)).Color)).Strict(),
        Level = random.Uniform(0.03d, 0.5d),
        Gradient = new(random.Uniform(0d, 0.6d), random.Uniform(0d, 0.6d)),
        Tint = random.Pick(toSeq(Gel.Items)).Color,
        Rim = random.Chance(0.4d) ? random.Uniform(0d, 1.2d) : 0f,
        Vignette = random.Chance(0.5d) ? random.Uniform(0d, 0.5d) : 0f,
        Blinds = random.Pick([0f, 0f, 0f, 5f, 7f]),
        Dapples = random.Pick([0, 0, 0, 12]),
    });
    public static readonly ReferenceDistribution Vivid = new(nameof(Vivid), static random => new() {
        Highlights = random.Pick(random.Pick(s_vividSets)).Map(gel => new Highlight(
            s_vividGels[gel].Slot + new Vector2(random.Uniform(-0.08d, 0.08d), random.Uniform(-0.08d, 0.08d)),
            random.Uniform(1.3d, 2.1d), random.Uniform(0.85d, 1.45d), s_vividGels[gel].Color))
            .Strict(),
        Level = random.Uniform(0.03d, 0.1d),
        Gradient = new(random.Uniform(0d, 0.15d), random.Uniform(0d, 0.15d)),
        Tint = new(0.42f, 0.46f, 0.52f),
        Rim = random.Chance(0.25d) ? random.Uniform(0d, 0.5d) : 0f,
        Vignette = random.Uniform(0.15d, 0.45d),
    });
    public static readonly ReferenceDistribution Soft = new(nameof(Soft), static random => new() {
        Highlights = toSeq(Range(0, random.Count(1, 2))).Map(_ => new Highlight(
            new(random.Uniform(-0.45d, 0.45d), random.Uniform(-0.35d, 0.55d)), random.Uniform(0.55d, 1d), random.Uniform(0.35d, 0.65d),
            random.Pick<Vector3>([new(1f, 0.96f, 0.92f), new(0.94f, 0.96f, 1f), new(0.98f, 0.95f, 0.9f)]))).Strict(),
        Level = random.Uniform(0.32d, 0.55d),
        Gradient = new(random.Uniform(0d, 0.25d), random.Uniform(0d, 0.25d)),
        Tint = random.Pick<Vector3>([new(0.97f, 0.95f, 0.92f), new(0.93f, 0.95f, 0.98f)]),
        Vignette = random.Chance(0.3d) ? random.Uniform(0d, 0.2d) : 0f,
    });

    public ReferenceLighting Rolled(int seed) => Roll(new Xoshiro256StarStar(seed, threadSafe: false));

    [UseDelegateFromConstructor]
    private partial ReferenceLighting Roll(Random random);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class RandomDraws {
    extension(Random random) {
        public float Uniform(double low, double high) => (float)ContinuousUniform.Sample(random, low, high);

        public int Count(int low, int high) => DiscreteUniform.Sample(random, low, high);

        public bool Chance(double probability) => Bernoulli.Sample(random, probability) is 1;

        public T Pick<T>(Seq<T> items) => items[DiscreteUniform.Sample(random, 0, items.Count - 1)];
    }
}
