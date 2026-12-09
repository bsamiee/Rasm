using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Metal;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class GradientKind {
    public static readonly GradientKind Linear = new("linear");
    public static readonly GradientKind Radial = new("radial");
    public static readonly GradientKind Angular = new("angular");
    public static readonly GradientKind Box = new("box");

    public GradientKindCode Code => Map(linear: GradientKindCode.Linear, radial: GradientKindCode.Radial, angular: GradientKindCode.Angular, box: GradientKindCode.Box);
}

[SmartEnum<string>]
internal sealed partial class GridPattern {
    public static readonly GridPattern Lines = new("lines");
    public static readonly GridPattern Checker = new("checker");
    public static readonly GridPattern Brick = new("brick");

    public GridPatternCode Code => Map(lines: GridPatternCode.Lines, checker: GridPatternCode.Checker, brick: GridPatternCode.Brick);
}

internal sealed record GradientFill(GradientKind Kind, FieldPlacement Placement, ShortSideLength Width, ShortSideLength Height, Seq<RampStop> Colors, GeneratedLayer Layer) : IPixelStage<GradientFill> {
    public static GradientFill Default { get; } = new(GradientKind.Linear, FieldPlacement.Default, ShortSideLength.Create(1f / 2f), ShortSideLength.Create(1f / 2f), Presets.Grayscale, GeneratedLayer.Default);

    public static Fin<Option<PixelPass>> Pass(GradientFill state, PixelPass input, PassContext context) =>
        from colors in RampTables.Integral(state.Colors, context.Working)
        from sums in RampBlocks.Summed(colors, None, context)
        select Some(state.Layer.Over(input, new PixelPass.Kernel(
            new PixelKernel<RampGradient>(new RampGradient { Frame = state.Placement.Frame(context.Extent), Extent = new Vector2(state.Width, state.Height), Kind = state.Kind.Code }),
            sums, context.Extent)));
}

internal sealed record CornerGradient(
    Unicolour TopLeft, Unicolour TopRight,
    Unicolour BottomRight, Unicolour BottomLeft, GeneratedLayer Layer)
    : IPixelStage<CornerGradient> {
    public static CornerGradient Default { get; } = new(
        new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), GeneratedLayer.Default);

    public static Fin<Option<PixelPass>> Pass(CornerGradient state, PixelPass input, PassContext context) =>
        RampTables.Table(RampTables.Lights([state.TopLeft, state.TopRight, state.BottomRight, state.BottomLeft], context.Working), context)
            .Map(colors => Some(state.Layer.Over(input, new PixelPass.Kernel(PixelKernel.Named(typeof(CornerGradient).Assembly, "corner_colors"), [colors], context.Extent))));
}

internal sealed record Grid(
    GridPattern Pattern, FieldPlacement Placement, ShortSideLength Cell, float Aspect, float Offset, Unicolour LineColor,
    Unicolour CellColor, Unicolour AlternateColor, GeneratedLayer Layer, int Seed)
    : IPixelStage<Grid> {
    public Option<ShortSideLength> LineWidth { get; init; }
    public Option<ShortSideLength> Feather { get; init; }

    public static Grid Default { get; } = new(
        GridPattern.Lines, FieldPlacement.Default, ShortSideLength.Create(1f / 3f), 1f, 0f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d),
        new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), GeneratedLayer.Default, 0) {
        LineWidth = ShortSideLength.Create(2f * (0.02f + (0.18f * 0.2f)) * (0.1f + (0.4f * 0.1f)) / 3f),
    };

    public static Fin<Option<PixelPass>> Pass(Grid state, PixelPass input, PassContext context) =>
        from grid in Parameters(state, context.Extent)
        from colors in RampTables.Table(RampTables.Lights([state.LineColor, state.CellColor, state.AlternateColor], context.Working), context)
        select Some(state.Layer.Over(input, new PixelPass.Kernel(new PixelKernel<GridLayer>(grid), [colors], context.Extent)));

    private static Fin<GridLayer> Parameters(Grid state, PixelExtent extent) {
        BrickPattern lattice = new(
            state.Cell, state.Cell * state.Aspect, state.Offset, 2, 1f, 0, state.LineWidth.Share, state.Feather.Map(feather => DistanceField.Band(feather, extent)).IfNone(1f) / extent.ShortSide);
        Matrix3x2 frame = state.Placement.Frame(extent);
        Vector2 last = new(extent.Width - 1, extent.Height - 1);
        return Fault.Unless(
            FitsCellIndices(new Vector3(frame.M12, frame.M22, frame.M32), last, lattice.RowHeight, 0f)
            && FitsCellIndices(new Vector3(frame.M11, frame.M21, frame.M31), last, lattice.BrickWidth, lattice.Offset),
            ImagingReason.Range, (lattice.RowHeight, lattice.BrickWidth, lattice.Offset, frame, extent))
            .Map(_ => new GridLayer {
                Frame = frame, Seed = NoiseStream.Grid.Seed(state.Seed).Parameters, Pattern = state.Pattern.Code,
                RowHeight = lattice.RowHeight, BrickWidth = lattice.BrickWidth, Offset = lattice.Offset, OffsetFrequency = lattice.OffsetFrequency,
                Squash = lattice.Squash, SquashFrequency = lattice.SquashFrequency, MortarSize = lattice.MortarSize, Band = lattice.Band,
            });
    }

    private static bool FitsCellIndices(Vector3 axis, Vector2 last, float span, float offset) {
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

internal sealed record Stripes(
    WaveProfile Profile, FieldPlacement Placement, ShortSideLength Wavelength, Angle Bend, float Phase, float Speed, Seq<RampStop> Colors, GeneratedLayer Layer, Timing Timing)
    : IPixelStage<Stripes> {
    public static Stripes Default { get; } = new(WaveProfile.Sine, FieldPlacement.Default, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f, Presets.Grayscale, GeneratedLayer.Default, Timing.Default);

    public static Fin<Option<PixelPass>> Pass(Stripes state, PixelPass input, PassContext context) =>
        from colors in RampTables.Levels(state.Colors, context.Working)
        from sums in RampBlocks.Summed(colors, Some(state.Profile), context)
        let time = state.Timing.At(context).TotalSeconds
        let travel = state.Speed * time
        let start = (state.Phase % 1f) + (travel % 1d) + (double.FusedMultiplyAdd(state.Speed, time, -travel) % 1d)
        select Some(state.Layer.Over(input, new PixelPass.Kernel(
            new PixelKernel<StripeLayer>(new StripeLayer {
                Frame = state.Placement.Frame(context.Extent), Bend = (float)state.Bend.Radians, Wavelength = state.Wavelength, Start = (float)(start - double.Floor(start)),
            }),
            sums, context.Extent)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class RampBlocks {
    private const int Bins = 64;
    private const int Groups = 8;

    public static Fin<Seq<PixelPass>> Summed(ColorRamp ramp, Option<WaveProfile> profile, PassContext context) =>
        from table in RampTables.Table(ramp.Samples, context)
        from extent in PixelExtent.Validated(Bins, ramp.Samples.Length / Bins)
        from blocks in PixelExtent.Validated(Groups, extent.Height / Groups)
        let bins = new PixelPass.Kernel(
            new PixelKernel<RampBins>(new RampBins { HasProfile = profile.IsSome.Flag, Profile = profile.Map(static wave => wave.Code).IfNone(default(WaveProfileCode)), Offset = ramp.Sampling.Offset }),
            [table], extent)
        let within = new PixelPass.Filtered(bins, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true))
        let totals = new PixelPass.Kernel(PixelKernel.Named(typeof(RampBlocks).Assembly, "ramp_totals"), [bins, within], blocks)
        select Seq<PixelPass>(bins, within, totals, new PixelPass.Filtered(totals, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: false)));
}
