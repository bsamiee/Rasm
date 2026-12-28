using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record NetworkLayer(int Guides, int Targets) {
    public int Width { get; init; } = 32;
    public int Hidden { get; init; }
    public int Side { get; init; } = 3;
    public float Spacing { get; init; } = 1f;
    public float Slope { get; init; }
    public float Narrowing { get; init; }
    public float Widening { get; init; }
    public float Kept { get; init; }
    public bool Weighs { get; init; }
}

public sealed record ImageNetwork(Seq<NetworkLayer> Layers, ReadOnlyMemory<float> Weights);

public sealed record NetworkGrade(ImageNetwork Network, Seq<Picture> Guides, PixelExtent Grid, Vector2 Range, Vector2 Stops, Gamut Working) : ImageFilter {
    public float Strength { get; init; } = 1f;
}
