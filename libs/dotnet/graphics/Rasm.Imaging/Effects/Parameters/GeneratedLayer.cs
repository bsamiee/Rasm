using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GeneratedLayer(BlendingMode Mode, float Exposure) {
    public static GeneratedLayer Default { get; } = new(BlendingMode.Normal, 0f);
    public static GeneratedLayer Added { get; } = Default with { Mode = BlendingMode.Add };

    public PixelPass Over(PixelPass input, PixelPass layer, float opacity = 1f) => Mode.Layered(input, layer.Exposed(Exposure), opacity);
}
