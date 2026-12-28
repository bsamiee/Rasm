using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A product at every pixel, reading the first Guides pictures followed by all targets of the preceding layer")]
public sealed record NetworkLayer(int Guides, int Targets) {
    [Description("Numbers returned by each product, 32 or 64")] public int Width { get; init; } = 32;
    [Description("Products after the first")] public int Hidden { get; init; }
    [Description("Odd number of taps along each side of the neighborhood")] public int Side { get; init; } = 3;
    [Description("Pixels between taps in the output picture")] public float Spacing { get; init; } = 1f;
    [Description("Share of negative sums passed between products")] public float Slope { get; init; }
    [Description("Gain before taking the logarithm of the first input, zero for no conversion")] public float Narrowing { get; init; }
    [Description("Gain reversed on the first target, zero for no conversion")] public float Widening { get; init; }
    [Description("Share of the first picture kept in the first target")] public float Kept { get; init; }
    [Description("Use products as weights over the first picture's neighborhood and return one picture")] public bool Weighs { get; init; }
}

[Description("Layers with their weights in order. Each layer holds the rows of its products side by side, then all their biases")]
public sealed record ImageNetwork(Seq<NetworkLayer> Layers, ReadOnlyMemory<float> Weights);

[Description("Grade a picture from a grid of gains and offsets, one pair of targets per slice of light")]
public sealed record NetworkGrade(ImageNetwork Network, Seq<Picture> Guides, PixelExtent Grid, Vector2 Range, Vector2 Stops, Gamut Working) : ImageFilter {
    [Description("Share of the graded color in the result")] public float Strength { get; init; } = 1f;
}
