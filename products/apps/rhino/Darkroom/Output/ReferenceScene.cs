using System.Numerics;
using System.Globalization;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.Random;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Metal;

namespace Darkroom.Output;

internal static class ReferenceScene {
    internal static IO<PixelFrame> Rendered(ReferenceChoice choice, PixelExtent extent) {
        ReferenceLighting lighting = choice.Distribution.Map(distribution => distribution.Rolled(choice.Seed)).IfNone(choice.Preset.Lighting);
        ColorEncoding encoding = new(Gamut.StandardRgb, new Transfer.Linear());
        return PassEncoder.Rendered(new PixelPass.Generated(extent, new ProceduralField.ReferenceScene(lighting, choice.Seed)), extent)
            .Map(frame => frame.As(frame.Content.Encoded(encoding)));
    }

    internal static FileMetadata Described(ReferenceChoice choice, FileMetadata metadata)
        => metadata with {
            Fields = metadata.Fields.Add(nameof(ReferenceChoice.Seed), choice.Seed.ToString(CultureInfo.InvariantCulture))
                .Add(choice.Distribution.IsSome ? nameof(ReferenceDistribution) : nameof(ReferencePreset),
                    choice.Distribution.Map(static distribution => distribution.Key).IfNone(choice.Preset.Key)),
        };
}

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class ReferencePreset {
    public static readonly ReferencePreset GoldenHour = new("golden-hour", new() {
        Level = 0.2f, Gradient = new(0.9f, 0.1f), Tint = Gel.Warm, Highlights = [new(new(0.7f, 0.3f), 1.2f, 0.7f, Gel.Warm)],
    });
    public static readonly ReferencePreset Sunrise = new("sunrise", new() {
        Level = 0.16f, Gradient = new(0.5f, 0.2f), Tint = new(1f, 0.7f, 0.45f), Highlights = [new(new(-0.6f, -0.2f), 1.4f, 0.8f, new(1f, 0.65f, 0.4f))],
    });
    public static readonly ReferencePreset Sunset = new("sunset", new() {
        Level = 0.18f, Gradient = new(0.6f, 0f), Tint = Gel.DeepWarm, Highlights = [new(new(0.6f, -0.25f), 1.3f, 0.9f, Gel.DeepWarm)], Vignette = 0.3f,
    });
    public static readonly ReferencePreset BlueHour = new("blue-hour", new() { Level = 0.12f, Gradient = new(0f, 0.6f), Tint = Gel.Cool });
    public static readonly ReferencePreset Twilight = new("twilight", new() {
        Level = 0.1f, Gradient = new(0f, 0.5f), Tint = new(0.7f, 0.6f, 1f), Highlights = [new(new(0f, 0.8f), 1f, 0.4f, Gel.Magenta)],
    });
    public static readonly ReferencePreset Midday = new("midday", new() {
        Level = 0.4f, Gradient = new(0f, 0.5f), Tint = Gel.Neutral, Highlights = [new(new(0.1f, 0.8f), 1.4f, 0.6f, Gel.Neutral)],
    });
    public static readonly ReferencePreset HarshNoon = new("harsh-noon", new() {
        Level = 0.25f, Highlights = [new(new(0f, 0.85f), 3f, 1.1f, Gel.Neutral)], Vignette = 0.45f,
    });
    public static readonly ReferencePreset Overcast = new("overcast", new() { Level = 0.55f, Gradient = new(0f, 0.25f), Tint = new(0.95f, 0.97f, 1f) });
    public static readonly ReferencePreset FoggyMorn = new("foggy-morn", new() { Level = 0.5f, Gradient = new(0f, 0.3f), Tint = new(0.9f, 0.95f, 1f), Vignette = 0.2f });
    public static readonly ReferencePreset NightSky = new("night-sky", new() {
        Level = 0.04f, Gradient = new(0f, 0.25f), Tint = Gel.Cool, Highlights = [new(new(0.4f, 0.8f), 6f, 0.5f, new(0.8f, 0.9f, 1f))],
    });
    public static readonly ReferencePreset TopSky = new("top-sky", new() { Level = 0.08f, Gradient = new(0f, 0.95f), Tint = new(0.85f, 0.92f, 1f) });
    public static readonly ReferencePreset Softbox = new("softbox", new() { Level = 0.5f, Highlights = [new(new(0f, 0.4f), 0.6f, 0.5f, Gel.Neutral)] });
    public static readonly ReferencePreset SoftboxL = new("softbox-l", new() { Level = 0.18f, Highlights = [new(new(-0.6f, 0.35f), 0.9f, 0.8f, Gel.Neutral)] });
    public static readonly ReferencePreset SoftboxR = new("softbox-r", new() { Level = 0.18f, Highlights = [new(new(0.6f, 0.35f), 0.9f, 0.8f, Gel.Neutral)] });
    public static readonly ReferencePreset BeautyDish = new("beauty-dish", new() {
        Level = 0.2f, Highlights = [new(new(0f, 0.45f), 1.6f, 0.9f, Gel.Neutral)], Rim = 0.25f,
    });
    public static readonly ReferencePreset RingLight = new("ring-light", new() {
        Level = 0.18f, Highlights = [new(new(0f, 0f), 0.8f, 0.7f, Gel.Neutral)], Rim = 0.7f,
    });
    public static readonly ReferencePreset Clamshell = new("clamshell", new() {
        Level = 0.25f, Highlights = [new(new(0f, 0.6f), 1.2f, 0.7f, Gel.Neutral), new(new(0f, -0.6f), 1.2f, 0.45f, Gel.Neutral)],
    });
    public static readonly ReferencePreset Butterfly = new("butterfly", new() { Level = 0.2f, Highlights = [new(new(0f, 0.55f), 1.4f, 0.85f, new(1f, 0.95f, 0.9f))] });
    public static readonly ReferencePreset BroadLight = new("broad-light", new() { Level = 0.16f, Highlights = [new(new(-0.45f, 0.25f), 1f, 0.85f, new(1f, 0.96f, 0.9f))] });
    public static readonly ReferencePreset ShortLight = new("short-light", new() {
        Level = 0.12f, Highlights = [new(new(0.55f, 0.3f), 1.3f, 0.85f, new(1f, 0.96f, 0.9f))], Vignette = 0.2f,
    });
    public static readonly ReferencePreset HighKey = new("high-key", new() { Level = 0.7f, Highlights = [new(new(0f, 0.5f), 0.7f, 0.4f, Gel.Neutral)] });
    public static readonly ReferencePreset LowKey = new("low-key", new() {
        Level = 0.03f, Highlights = [new(new(0.45f, 0.2f), 2.2f, 1f, new(1f, 0.97f, 0.92f))], Vignette = 0.5f,
    });
    public static readonly ReferencePreset Rembrandt = new("rembrandt", new() { Level = 0.06f, Highlights = [new(new(-0.5f, 0.45f), 1.6f, 1.1f, Gel.Warm)] });
    public static readonly ReferencePreset RembrandtR = new("rembrandt-r", new() { Level = 0.06f, Highlights = [new(new(0.5f, 0.45f), 1.6f, 1.1f, Gel.Warm)] });
    public static readonly ReferencePreset Loop = new("loop", new() { Level = 0.12f, Highlights = [new(new(0.35f, 0.3f), 1.4f, 0.95f, new(1f, 0.95f, 0.88f))] });
    public static readonly ReferencePreset Split = new("split", new() {
        Level = 0.05f, Highlights = [new(new(0.85f, 0.1f), 2f, 1.1f, new(1f, 0.97f, 0.92f))], Vignette = 0.35f,
    });
    public static readonly ReferencePreset UnderLight = new("under-light", new() { Level = 0.06f, Highlights = [new(new(0f, -0.7f), 1.6f, 1f, new(1f, 0.95f, 0.9f))] });
    public static readonly ReferencePreset HairLight = new("hair-light", new() {
        Level = 0.1f, Highlights = [new(new(0f, 0.5f), 1f, 0.5f, Gel.Neutral)], Rim = 0.9f,
    });
    public static readonly ReferencePreset Noir = new("noir", new() {
        Level = 0.02f, Highlights = [new(new(-0.8f, 0.35f), 2.4f, 1.2f, Gel.Neutral)], Blinds = 6f, Vignette = 0.55f,
    });
    public static readonly ReferencePreset TealOrange = new("teal-orange", new() {
        Level = 0.08f, Highlights = [new(new(0.6f, 0.25f), 1.2f, 0.9f, Gel.DeepWarm), new(new(-0.6f, -0.1f), 1f, 0.6f, Gel.Teal)],
    });
    public static readonly ReferencePreset NeonMagentaCyan = new("neon-magenta-cyan", new() {
        Level = 0.04f, Highlights = [new(new(-0.55f, 0.3f), 1.2f, 0.9f, Gel.Magenta), new(new(0.55f, -0.1f), 1.2f, 0.9f, Gel.Cyan)],
    });
    public static readonly ReferencePreset NeonBluePink = new("neon-blue-pink", new() {
        Level = 0.04f, Highlights = [new(new(-0.5f, 0f), 1.2f, 0.9f, Gel.Blue), new(new(0.55f, 0.3f), 1.2f, 0.9f, Gel.Pink)],
    });
    public static readonly ReferencePreset Candlelight = new("candlelight", new() {
        Level = 0.05f, Highlights = [new(new(0f, -0.1f), 1.8f, 1f, Gel.Fire)], Vignette = 0.5f,
    });
    public static readonly ReferencePreset Firelight = new("firelight", new() {
        Level = 0.06f, Gradient = new(0f, -0.1f), Tint = Gel.Fire, Highlights = [new(new(0f, -0.5f), 1f, 0.9f, Gel.Fire)], Vignette = 0.35f,
    });
    public static readonly ReferencePreset Moonlight = new("moonlight", new() {
        Level = 0.05f, Highlights = [new(new(-0.4f, 0.5f), 1.4f, 0.7f, Gel.Sky)], Vignette = 0.3f,
    });
    public static readonly ReferencePreset MoonlitWindow = new("moonlit-window", new() {
        Level = 0.04f, Highlights = [new(new(0.5f, 0.2f), 1f, 0.8f, Gel.Sky)], Blinds = 5f, Vignette = 0.35f,
    });
    public static readonly ReferencePreset HorrorUp = new("horror-up", new() {
        Level = 0.04f, Highlights = [new(new(0f, -0.7f), 1.6f, 1f, Gel.Green)], Vignette = 0.45f,
    });
    public static readonly ReferencePreset Window = new("window", new() { Level = 0.12f, Highlights = [new(new(0.55f, 0.35f), 0.8f, 0.85f, new(1f, 0.98f, 0.92f))] });
    public static readonly ReferencePreset WindowBlind = new("window-blind", new() {
        Level = 0.1f, Highlights = [new(new(0.5f, 0.3f), 0.8f, 0.9f, Gel.Warm)], Blinds = 7f,
    });
    public static readonly ReferencePreset Forest = new("forest", new() { Level = 0.1f, Gradient = new(0f, 0.3f), Tint = Gel.Green, Dapples = 14 });
    public static readonly ReferencePreset Underwater = new("underwater", new() { Level = 0.12f, Gradient = new(0f, 0.4f), Tint = Gel.Teal, Dapples = 12 });
    public static readonly ReferencePreset SnowBounce = new("snow-bounce", new() {
        Level = 0.6f, Gradient = new(0f, 0.2f), Tint = new(0.95f, 0.98f, 1f), Highlights = [new(new(0f, -0.5f), 0.8f, 0.3f, Gel.Neutral)],
    });
    public static readonly ReferencePreset Desert = new("desert", new() {
        Level = 0.35f, Gradient = new(0.2f, 0.4f), Tint = new(1f, 0.85f, 0.6f), Highlights = [new(new(0.3f, 0.7f), 1.4f, 0.6f, Gel.Warm)],
    });
    public static readonly ReferencePreset StreetLamp = new("street-lamp", new() {
        Level = 0.03f, Highlights = [new(new(0f, 0.4f), 2f, 1f, new(1f, 0.8f, 0.5f))], Vignette = 0.6f,
    });
    public static readonly ReferencePreset StageSpot = new("stage-spot", new() {
        Level = 0.02f, Highlights = [new(new(0f, 0.6f), 2.6f, 1.2f, Gel.Neutral)], Vignette = 0.6f,
    });
    public static readonly ReferencePreset ConcertRgb = new("concert-rgb", new() {
        Level = 0.04f, Highlights = [new(new(-0.6f, 0.4f), 1.4f, 0.8f, Gel.Blue), new(new(0f, 0.5f), 1.4f, 0.8f, Gel.Magenta), new(new(0.6f, 0.4f), 1.4f, 0.8f, Gel.Cyan)],
    });
    public static readonly ReferencePreset SciFi = new("sci-fi", new() {
        Level = 0.06f, Highlights = [new(new(0.5f, 0f), 1f, 0.7f, Gel.Cyan)], Blinds = 4f, Vignette = 0.3f,
    });

    public ReferenceLighting Lighting { get; }
}

[SmartEnum<string>]
internal sealed partial class ReferenceDistribution {
    private static readonly Seq<(Vector3 Color, Vector2 Slot)> s_vividGels = [
        (new(1.4f, 0.12f, 0.85f), new(-0.62f, 0.18f)), (new(0.15f, 0.75f, 1.35f), new(0.62f, 0.18f)), (new(1.35f, 0.55f, 0.05f), new(0f, 0.58f)),
        (new(0.25f, 1.05f, 0.35f), new(-0.38f, -0.42f)), (new(0.75f, 0.25f, 1.35f), new(0.38f, -0.42f))];
    private static readonly Seq<Seq<Seq<int>>> s_vividSets = [[[0, 1, 3], [0, 1, 4], [0, 2, 4], [1, 2, 4]], [[0, 1, 2, 3], [0, 1, 3, 4], [0, 2, 3, 4]], [[0, 1, 2, 3, 4]]];

    public static readonly ReferenceDistribution Balanced = new("balanced", static random => new() {
        Highlights = toSeq(Range(0, random.Count(1, 3))).Map(_ => new Highlight(
            new(random.Uniform(-0.8d, 0.8d), random.Uniform(-0.7d, 0.85d)), random.Uniform(0.7d, 2.4d), random.Uniform(0.5d, 1.1d), random.Pick(Gel.All))).Strict(),
        Level = random.Uniform(0.03d, 0.5d),
        Gradient = new(random.Uniform(0d, 0.6d), random.Uniform(0d, 0.6d)),
        Tint = random.Pick(Gel.All),
        Rim = random.Chance(0.4d) ? random.Uniform(0d, 1.2d) : 0f,
        Vignette = random.Chance(0.5d) ? random.Uniform(0d, 0.5d) : 0f,
        Blinds = random.Pick([0f, 0f, 0f, 5f, 7f]),
        Dapples = random.Pick([0, 0, 0, 12]),
    });
    public static readonly ReferenceDistribution Vivid = new("vivid", static random => new() {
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
    public static readonly ReferenceDistribution Soft = new("soft", static random => new() {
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

file static class Gel {
    public static readonly Vector3 Warm = new(1f, 0.78f, 0.5f);
    public static readonly Vector3 DeepWarm = new(1f, 0.58f, 0.28f);
    public static readonly Vector3 Neutral = Vector3.One;
    public static readonly Vector3 Cool = new(0.6f, 0.72f, 1f);
    public static readonly Vector3 Sky = new(0.5f, 0.68f, 1f);
    public static readonly Vector3 Magenta = new(1f, 0.3f, 0.85f);
    public static readonly Vector3 Cyan = new(0.2f, 0.85f, 0.95f);
    public static readonly Vector3 Pink = new(1f, 0.45f, 0.7f);
    public static readonly Vector3 Blue = new(0.3f, 0.5f, 1f);
    public static readonly Vector3 Green = new(0.45f, 0.95f, 0.5f);
    public static readonly Vector3 Fire = new(1f, 0.5f, 0.2f);
    public static readonly Vector3 Teal = new(0.2f, 0.72f, 0.72f);

    public static readonly Seq<Vector3> All = [Warm, DeepWarm, Neutral, Cool, Sky, Magenta, Cyan, Pink, Blue, Green, Fire, Teal];
}

file static class RandomDraws {
    extension(Random random) {
        public float Uniform(double low, double high) => (float)ContinuousUniform.Sample(random, low, high);

        public int Count(int low, int high) => DiscreteUniform.Sample(random, low, high);

        public bool Chance(double probability) => Bernoulli.Sample(random, probability) is 1;

        public T Pick<T>(Seq<T> items) => items[DiscreteUniform.Sample(random, 0, items.Count - 1)];
    }
}
