using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet;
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
    [Range(0, 16)]
    public int OffsetPeriod { get; init; } = 2;

    [Description("Width multiplier for shortened rows")]
    public Factor Squash { get; init; } = Factor.Unit;

    [Description("Shorten every N rows, 0 keeps all rows the same width")]
    [Range(0, 16)]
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

public sealed record Stripes(
    WaveProfile Profile,
    FieldPlacement Placement,
    [property: Usual(0.02d, 0.5d)] ShortSideLength Wavelength,
    [property: Description("Angle folding the stripes into chevrons about the vertical axis of their placement")] Angle Bend,
    [property: Description("Start of the first wave in turns")] float Phase,
    [property: Description("Waves passing per second")] float Speed,
    ColorRamp Colors) : IEffect<Stripes> {
    public static Stripes Default { get; } = new(WaveProfile.Sine, FieldPlacement.Default, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f,
        Ramps.Threshold(new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d, 0.4d), Fraction.MinValue, Fraction.MaxValue));

    [Description("Share of a square-wave period occupied by the last ramp color")]
    public Fraction Duty { get; init; } = Fraction.Half;

    [Description("Blend from straight or bent stripes to concentric rings")]
    public Fraction Radial { get; init; }

    public static Stripes Rings { get; } = Default with { Radial = Fraction.MaxValue };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs
        => Speed switch {
            0f => EffectNeeds.None,
            _ => Clock.Needs,
        };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from span in Fault.Unless(Wavelength > 0f, ImagingReason.Range, Wavelength)
           from colors in RampTable.Of(Colors, context.Working, count: 4096)
           let time = Clock.At(context).Held.TotalSeconds
           let travel = Speed * time
           let start = Phase % 1f + travel % 1d + double.FusedMultiplyAdd(Speed, time, -travel) % 1d
           select Some(context.Layer(new ProceduralField.Stripes(
               colors, context.Encoding, Profile, context.Frame(Placement), Bend, Wavelength, (float)(start - double.Floor(start)), (float)Duty, (float)Radial)));
}
