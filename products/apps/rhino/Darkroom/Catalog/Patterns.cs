using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Chain;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Metal.Encoding;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct RampGradient(Matrix4x4 Frame, Vector2 Extent, uint Kind);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct CornerColors(Vector2 Extent);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct GridLayer(
    Matrix4x4 Frame, float RowHeight, float BrickWidth, float Offset, int OffsetFrequency, float Squash, int SquashFrequency, float MortarSize, float Band, uint Pattern, HashSeed Seed);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct StripeBins(uint Profile);

[StructLayout(LayoutKind.Sequential)]
internal readonly record struct StripeLayer(Matrix4x4 Frame, Vector2 Bend, float Wavelength, float Start, float Width);

[SmartEnum<string>]
internal sealed partial class GradientKind {
    public static readonly GradientKind Linear = new("linear");
    public static readonly GradientKind Radial = new("radial");
    public static readonly GradientKind Angular = new("angular");
    public static readonly GradientKind Box = new("box");

    public uint Code => (uint)Map(linear: GradientKindCode.Linear, radial: GradientKindCode.Radial, angular: GradientKindCode.Angular, box: GradientKindCode.Box);
}

[SmartEnum<string>]
internal sealed partial class GridPattern {
    public static readonly GridPattern Lines = new("lines");
    public static readonly GridPattern Checker = new("checker");
    public static readonly GridPattern Brick = new("brick");

    public uint Code => (uint)Map(lines: GridPatternCode.Lines, checker: GridPatternCode.Checker, brick: GridPatternCode.Brick);
}

internal sealed record Gradient(GradientKind Kind, FieldPlacement Placement, ShortSideLength Width, ShortSideLength Height, Seq<RampStop> Colors, GeneratedLayer Layer) : IPixelStage<Gradient> {
    public static Gradient Default { get; } = new(GradientKind.Linear, FieldPlacement.Default, ShortSideLength.Create(1f / 2f), ShortSideLength.Create(1f / 2f), Presets.Grayscale, GeneratedLayer.Default);

    public static Fin<Option<PixelPass>> Pass(Gradient state, PixelPass input, PassContext context) =>
        from colors in RampLight.Integral(state.Colors, context.Working)
        from bins in RampLight.Associated(colors.Samples, context)
        select Some(state.Layer.Over(input, new PixelPass.Kernel(
            new PixelKernel<RampGradient>(new RampGradient(
                new Matrix4x4(state.Placement.Frame(context.Extent)), new Vector2(state.Width, state.Height), state.Kind.Code)),
            [bins, new PixelPass.Filtered(bins, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true))], context.Extent)));
}

internal sealed record CornerGradient(
    Unicolour TopLeft, Unicolour TopRight,
    Unicolour BottomRight, Unicolour BottomLeft, GeneratedLayer Layer)
    : IPixelStage<CornerGradient> {
    public static CornerGradient Default { get; } = new(
        new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), GeneratedLayer.Default);

    public static Fin<Option<PixelPass>> Pass(CornerGradient state, PixelPass input, PassContext context) =>
        RampLight.Table(RampLight.Lights([state.TopLeft, state.TopRight, state.BottomRight, state.BottomLeft], context.Working), context)
            .Map(colors => Some(state.Layer.Over(input, new PixelPass.Kernel(new PixelKernel<CornerColors>(new CornerColors(context.Extent.Point(Vector2.One))), [colors], context.Extent))));
}

internal sealed record Grid(
    GridPattern Pattern, FieldPlacement Placement, ShortSideLength Cell, float Aspect, float Offset, Unicolour LineColor,
    Unicolour CellColor, Unicolour AlternateColor, GeneratedLayer Layer, int Seed)
    : IPixelStage<Grid> {
    private const uint Stream = 18u;

    public Option<ShortSideLength> LineWidth { get; init; }
    public Option<ShortSideLength> Feather { get; init; }

    public static Grid Default { get; } = new(
        GridPattern.Lines, FieldPlacement.Default, ShortSideLength.Create(1f / 3f), 1f, 0f, new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d),
        new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), GeneratedLayer.Default, 0) {
        LineWidth = ShortSideLength.Create(2f * (0.02f + (0.18f * 0.2f)) * (0.1f + (0.4f * 0.1f)) / 3f),
    };

    public static Fin<Option<PixelPass>> Pass(Grid state, PixelPass input, PassContext context) =>
        from colors in RampLight.Table(RampLight.Lights([state.LineColor, state.CellColor, state.AlternateColor], context.Working), context)
        let lattice = new BrickPattern(
            state.Cell, state.Cell * state.Aspect, state.Offset, 2, 1f, 0, state.LineWidth.Share, state.Feather.Map(feather => DistanceField.Band(feather, context.Extent)).IfNone(1f) / context.Extent.ShortSide)
        select Some(state.Layer.Over(input, new PixelPass.Kernel(
            new PixelKernel<GridLayer>(new GridLayer(
                new Matrix4x4(state.Placement.Frame(context.Extent)), lattice.RowHeight, lattice.BrickWidth, lattice.Offset, lattice.OffsetFrequency, lattice.Squash, lattice.SquashFrequency,
                lattice.MortarSize, lattice.Band, state.Pattern.Code, new HashSeed(state.Seed, 0u, Stream))),
            [colors], context.Extent)));
}

internal sealed record Stripes(
    WaveProfile Profile, FieldPlacement Placement, ShortSideLength Wavelength, Angle Bend, float Phase, float Speed, Seq<RampStop> Colors, GeneratedLayer Layer, Timing Timing)
    : IPixelStage<Stripes> {
    public static Stripes Default { get; } = new(WaveProfile.Sine, FieldPlacement.Default, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f, Presets.Grayscale, GeneratedLayer.Default, Timing.Default);

    public static Fin<Option<PixelPass>> Pass(Stripes state, PixelPass input, PassContext context) =>
        from colors in RampLight.Integral(state.Colors, context.Working)
        from table in RampLight.Table(colors.Samples, context)
        from extent in PixelExtent.Validated(colors.Samples.Length, 1)
        let bins = new PixelPass.Kernel(new PixelKernel<StripeBins>(new StripeBins(state.Profile.Code)), [table], extent)
        let start = state.Phase + ((double)state.Speed * (float)state.Timing.At(context).TotalSeconds)
        let bend = float.SinCos((float)state.Bend.Radians)
        select Some(state.Layer.Over(input, new PixelPass.Kernel(
            new PixelKernel<StripeLayer>(new StripeLayer(
                new Matrix4x4(state.Placement.Frame(context.Extent)), new Vector2(bend.Sin, bend.Cos), state.Wavelength, (float)(start - double.Floor(start)),
                (float)(1d / state.Wavelength.Pixels(context.Extent)))),
            [bins, new PixelPass.Filtered(bins, new ImageFilter.CumulativeSum(Axis: 1, Exclusive: true))], context.Extent)));
}
