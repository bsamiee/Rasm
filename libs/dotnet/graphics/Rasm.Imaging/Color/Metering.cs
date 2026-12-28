using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class Metering {
    public const float MiddleGray = 0.18f;

    public float Low { get; }
    public float High { get; }
    public float Center { get; }
    public Vector2 Start { get; }
    public Vector2 End { get; }

    [MethodShape]
    public static Fin<Metering> Validated(float low, float high, float center, Vector2 start, Vector2 end)
        => Fault.Unless(
                low is >= 0f and <= 1f && high >= low && high <= 1f && center is >= 0f and <= 1f
                && Vector2.AllWhereAllBitsSet(Vector2.GreaterThanOrEqual(start, Vector2.Zero) & Vector2.LessThanOrEqual(start, end) & Vector2.LessThanOrEqual(end, Vector2.One)),
                ImagingReason.Range, (low, high, center, start, end))
            .Map(_ => new Metering(low, high, center, start, end));

    public static float Light(double stops) => (float)(MiddleGray * double.Exp2(stops));

    public static float Stops(float light) => float.Log2(float.Max(light, 0f) / MiddleGray);

    public Rectangle Window(PixelExtent extent) {
        Vector2 start = Vector2.Round(extent.Point(Start), MidpointRounding.ToEven);
        Vector2 end = Vector2.Round(extent.Point(End), MidpointRounding.ToEven);
        return Rectangle.FromLTRB(int.Min((int)start.X, extent.Width), int.Min((int)start.Y, extent.Height),
            int.Min((int)end.X, extent.Width), int.Min((int)end.Y, extent.Height));
    }
}
