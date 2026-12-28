using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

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
