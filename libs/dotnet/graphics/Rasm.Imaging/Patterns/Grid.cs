using System.ComponentModel;
using System.Numerics;
using System.Text.Json;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class GridPattern {
    public static readonly GridPattern Lines = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Lines)));
    public static readonly GridPattern Checker = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Checker)));
    public static readonly GridPattern Brick = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Brick)));
    public static readonly GridPattern Dots = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Dots)));
    public static readonly GridPattern Hexagon = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Hexagon)));
    public static readonly GridPattern Triangle = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Triangle)));
}

public sealed record Grid(
    GridPattern Pattern,
    FieldPlacement Placement,
    [property: Description("Height of a row of cells")][property: Usual(0.02d, 0.5d)] ShortSideLength Cell,
    [property: Description("Brick width over cell height")] Factor Aspect,
    [property: Description("Shift of alternate rows as a share of a brick")] float Offset,
    Unicolour LineColor,
    Unicolour CellColor,
    [property: Description("Color of alternate checks, which each brick blends toward by a seeded draw")] Unicolour AlternateColor,
    int Seed = 0) : IEffect<Grid> {
    public static Grid Default { get; } = new(
        GridPattern.Lines, FieldPlacement.Default, ShortSideLength.Create(1f / 8f), Factor.Unit, 0f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d, 0.48d),
        new Unicolour(ColourSpace.Rgb, 0.10d, 0.14d, 0.18d, 0.17d), new Unicolour(ColourSpace.Rgb, 0.88d, 0.83d, 0.72d, 0.23d)) {
        LineWidth = ShortSideLength.Create(PixelExtent.Reference.Share(1.5d)),
    };

    public Option<ShortSideLength> LineWidth { get; init; }

    [Description("Offset every N rows, 0 keeps all rows aligned")]
    public int OffsetPeriod { get; init; } = 2;

    [Description("Width multiplier for shortened rows")]
    public Factor Squash { get; init; } = Factor.Unit;

    [Description("Shorten every N rows, 0 keeps all rows the same width")]
    public int SquashPeriod { get; init; }

    [Description("Share of alternate color available to a randomly colored cell")]
    public Fraction ColorSpread { get; init; } = Fraction.MaxValue;

    [Description("Width over which lines and cell edges soften, one pixel when none")]
    public Option<ShortSideLength> Feather { get; init; }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Matrix3x2 frame = context.Frame(Placement);
        Vector2 last = context.Extent.Point(Vector2.One);
        Vector3 across = new(frame.M11, frame.M21, frame.M31);
        float width = Cell * (float)Aspect;
        float shift = OffsetPeriod > 0 ? Offset : 0f;
        return Fault.Unless(
                Fits(new Vector3(frame.M12, frame.M22, frame.M32), last, Cell, 0f) && Fits(across, last, width, shift)
                    && (SquashPeriod <= 0 || (float)Squash is 1f || Fits(across, last, width * (float)Squash, shift)),
                ImagingReason.Range, this)
            .Map(_ => Some(context.Layer(new ProceduralField.Grid(
                this, frame, Feather.Map(feather => DistanceField.Band(feather, context.Canvas)).IfNone(1f) / context.Canvas.ShortSide, context.Seeded(Seed), context.Encoding))));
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
