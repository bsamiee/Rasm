using System.Numerics;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Grade;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HueRange(Vector3 Center, Vector3 Width, Vector3 Softness) {
    public static HueRange Open { get; } = new(Vector3.Zero, new Vector3(float.PositiveInfinity), Vector3.Zero);

    public ColorTransform Graded(GradingStyle style, Gamut working, float shift, float saturation, float stops) =>
        new ColorTransform.HueRange(this, style, working.Luminance, shift, saturation, float.Exp2(stops), Isolated: false);

    public ColorTransform Isolated(GradingStyle style, Gamut working) =>
        new ColorTransform.HueRange(this, style, working.Luminance, 0f, 1f, 1f, Isolated: true);
}
