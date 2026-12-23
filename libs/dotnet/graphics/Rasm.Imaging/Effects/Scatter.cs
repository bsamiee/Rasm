using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Scatter(
    [property: Description("Distance between places that can each hold one element")] ShortSideLength Spacing,
    [property: Description("Radius of the smallest element")] Varying<ShortSideLength> Size) {
    [Description("Share of places that hold an element")]
    [Range(0d, 1d)]
    public Varying<float> Density { get; init; } = 0.35f;

    [Description("Upper estimate of the number of elements across the frame before masks and fading")]
    public Option<int> ExpectedCount { get; init; }

    [Description("Stops of light each element gains")]
    public Varying<float> Brightness { get; init; } = 0f;

    [Description("0 places elements at random, 1 on a grid")]
    [Range(0d, 1d)]
    public float Evenness { get; init; }

    [Description("Levels of elements, each a quarter as many as the level before it")]
    [Range(1, 32)]
    public int Levels { get; init; } = 1;

    [Description("Doublings of size across one level")]
    public float Growth { get; init; }

    [Description("Stops of light gained across one level")]
    public float Rise { get; init; }

    [Description("Time an element stays before another takes its place, and none keeps it")]
    public Option<NodaTime.Duration> Life { get; init; }

    [Description("Share of its life an element takes to appear, the rest spent fading")]
    [Range(0d, 1d)]
    public float Onset { get; init; } = 0.5f;

    public int Seed { get; init; }

    public bool IsEmpty => Density.Value is 0f || (float)Size.Value is 0f || ExpectedCount.Exists(static count => count <= 0);

    public EffectNeeds Needs => Size.Needs + Density.Needs + Brightness.Needs;

    internal Varying<float> DensityAt(PixelExtent extent)
        => ExpectedCount.Map(count => {
            double levels = (1d - double.ScaleB(1d, -2 * Levels)) / (1d - 0.25d);
            double pitch = Spacing;
            double occupancy = int.Max(0, count) * pitch * pitch / (extent.Across(1f) * levels);
            return Density.Map(value => float.Min(value, (float)occupancy));
        }).IfNone(Density);

    public EffectNeeds Timed(EffectClock clock) => Life.Exists(static life => life > NodaTime.Duration.Zero) ? Needs + clock.Needs : Needs;
}
