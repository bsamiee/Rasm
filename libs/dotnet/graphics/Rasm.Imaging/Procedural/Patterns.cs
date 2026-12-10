using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Procedural;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GradientKind {
    public static readonly GradientKind Linear = new("linear");
    public static readonly GradientKind Radial = new("radial");
    public static readonly GradientKind Angular = new("angular");
    public static readonly GradientKind Box = new("box");
}

[SmartEnum<string>]
public sealed partial class GridPattern {
    public static readonly GridPattern Lines = new("lines");
    public static readonly GridPattern Checker = new("checker");
    public static readonly GridPattern Brick = new("brick");
}

public sealed record BrickPattern(float RowHeight, float BrickWidth, float Offset, int OffsetFrequency, float Squash, int SquashFrequency, float MortarSize, float Band) {
    public Fin<BrickPattern> Fitted(Matrix3x2 frame, PixelExtent extent) =>
        new Vector2(extent.Width - 1, extent.Height - 1) switch {
            var last => Fault.Unless(
                    Fits(new Vector3(frame.M12, frame.M22, frame.M32), last, RowHeight, 0f)
                        && Fits(new Vector3(frame.M11, frame.M21, frame.M31), last, BrickWidth, Offset)
                        && (SquashFrequency <= 0 || Fits(new Vector3(frame.M11, frame.M21, frame.M31), last, BrickWidth * Squash, Offset)),
                    ImagingReason.Range, (RowHeight, BrickWidth, Squash, Offset, frame, extent))
                .Map(_ => this),
        };

    private static bool Fits(Vector3 axis, Vector2 last, float span, float offset) {
        if (span <= 0f || !float.IsNormal(span) || !float.IsFinite(offset))
            return false;
        double horizontal = (double)axis.X * last.X;
        double vertical = (double)axis.Y * last.Y;
        double magnitude = double.Abs(horizontal) + double.Abs(vertical) + double.Abs(axis.Z);
        double roundoff = 4d * (float.BitIncrement(1f) - 1d);
        double error = ((magnitude * roundoff) + (5d * float.ScaleB(1f, -126))) / (1d - roundoff);
        float low = Down((double)Down(double.Min(horizontal, 0d) + double.Min(vertical, 0d) + axis.Z - error) / span);
        float high = Up((double)Up(double.Max(horizontal, 0d) + double.Max(vertical, 0d) + axis.Z + error) / span);
        const float Limit = -(float)int.MinValue;
        return Down((double)low + float.Min(offset, 0f)) > -Limit && Up((double)high + float.Max(offset, 0f)) < Limit;

        static float Down(double value) => (float)value is var nearest && nearest > value ? float.BitDecrement(nearest) : nearest;
        static float Up(double value) => (float)value is var nearest && nearest < value ? float.BitIncrement(nearest) : nearest;
    }
}

public abstract partial record ProceduralField {
    public sealed record RampGradient(ColorRamp Colors, ColorEncoding Encoding, GradientKind Kind, Matrix3x2 Frame, Vector2 Extent) : ProceduralField;

    public sealed record Stripes(ColorRamp Colors, ColorEncoding Encoding, WaveProfile Profile, Matrix3x2 Frame, Angle Bend, float Wavelength, float Start) : ProceduralField;

    public sealed record CornerColors(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft, ColorEncoding Encoding) : ProceduralField;

    public sealed record Grid(GridPattern Pattern, BrickPattern Lattice, Matrix3x2 Frame, Unicolour Line, Unicolour Cell, Unicolour Alternate, ColorEncoding Encoding, HashSeed Seed) : ProceduralField;
}
