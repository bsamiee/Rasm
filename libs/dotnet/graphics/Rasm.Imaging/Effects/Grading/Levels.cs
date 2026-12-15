using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Grading;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Levels(
    [property: Description("Scene light that becomes black"), Range(-1f, 1f)] float Black = 0f,
    [property: Description("Stops from black to scene light that becomes white"), Range(-8f, 8f)] float White = 0f) : IEffect<Levels> {
    public static Levels Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this == Default ? None
            : Some<PixelPass>(new PixelPass.Point(input, new ColorTransform.Range(Some((Black, 0f)), Some((Black + float.Exp2(White), 1f)), Clamps: false)));
}
