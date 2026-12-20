using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GridPattern {
    public static readonly GridPattern Lines = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Lines)));
    public static readonly GridPattern Checker = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Checker)));
    public static readonly GridPattern Brick = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Brick)));
    public static readonly GridPattern Dots = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Dots)));
    public static readonly GridPattern Hexagon = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Hexagon)));
    public static readonly GridPattern Triangle = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Triangle)));
}

public sealed record BrickPattern(float RowHeight, float BrickWidth, float Offset, int OffsetFrequency, float Squash, int SquashFrequency, float MortarSize, float Band) {
    public Fin<BrickPattern> Fitted(Matrix3x2 frame, PixelExtent extent) {
        Vector2 last = new(extent.Width - 1, extent.Height - 1);
        Vector3 across = new(frame.M11, frame.M21, frame.M31);
        float shift = OffsetFrequency > 0 ? Offset : 0f;
        return Fault.Unless(
                Fits(new Vector3(frame.M12, frame.M22, frame.M32), last, RowHeight, 0f)
                    && Fits(across, last, BrickWidth, shift)
                    && (SquashFrequency <= 0 || Squash is 1f || Fits(across, last, BrickWidth * Squash, shift)),
                ImagingReason.Range, (RowHeight, BrickWidth, Squash, Offset, frame, extent))
            .Map(_ => this);
    }

    private static bool Fits(Vector3 axis, Vector2 last, float span, float offset) {
        double horizontal = (double)axis.X * last.X;
        double vertical = (double)axis.Y * last.Y;
        double magnitude = double.Abs(horizontal) + double.Abs(vertical) + double.Abs(axis.Z);
        double roundoff = 4d * (float.BitIncrement(1f) - 1d);
        double error = (magnitude * roundoff + 5d * float.ScaleB(1f, -126)) / (1d - roundoff);
        return span > 0f && float.IsNormal(span) && Within(1d) && Within(-1d);

        bool Within(double sign) {
            double edge = double.Max(sign * horizontal, 0d) + double.Max(sign * vertical, 0d) + sign * axis.Z;
            float index = Up((double)Up(edge + error) / span);
            return Up(index + double.Max(sign * offset, 0d)) < -(float)int.MinValue;
        }

        static float Up(double value) => (float)value is var nearest && nearest < value ? float.BitIncrement(nearest) : nearest;
    }
}
