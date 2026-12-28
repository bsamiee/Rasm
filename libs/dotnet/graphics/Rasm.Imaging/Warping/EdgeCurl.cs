using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EdgeCurl(
    [property: Description("Share of the height each edge takes")][property: Range(0f, 0.5f, MinimumIsExclusive = true)] float Band = 0.18f,
    [property: Description("Short sides both edges roll toward the middle")] float Curl = 0.05f,
    [property: Description("Share by which the edges narrow")] float Pinch = 0.015f) : Displacement(WrapMode.Clamp), IEffect<EdgeCurl> {
    public static EdgeCurl Default { get; } = new();

    public override bool Idle => Curl is 0f && Pinch is 0f;

    private protected override Fin<Unit> Admitted
        => Fault.Unless(Band is > 0f and <= 0.5f && float.IsFinite(Curl) && float.IsFinite(Pinch), ImagingReason.Range, this);
}
