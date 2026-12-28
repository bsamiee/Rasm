using System.ComponentModel;
using MathNet.Numerics;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EffectReach(
    [property: Description("Pixels read on every side of one")] int Pixels,
    [property: Description("Pixels a window starts on a multiple of")] int Grid = 1) {
    public static EffectReach operator +(EffectReach first, EffectReach second)
        => new(first.Pixels + second.Pixels, (int)Euclid.LeastCommonMultiple(first.Grid, second.Grid));
}
