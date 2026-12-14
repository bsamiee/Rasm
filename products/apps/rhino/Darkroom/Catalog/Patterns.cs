using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using UnitsNet;
using Wacton.Unicolour;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record GradientFill(GradientKind Kind, FieldPlacement Placement, ShortSideLength Width, ShortSideLength Height, Seq<RampStop> Colors, GeneratedLayer Layer) : IPixelStage<GradientFill> {
    public static GradientFill Default { get; } = new(GradientKind.Linear, FieldPlacement.Default, ShortSideLength.Create(1f / 2f), ShortSideLength.Create(1f / 2f), RampStop.Grayscale, GeneratedLayer.Default);

    public static Fin<Option<PixelPass>> Pass(GradientFill state, PixelPass input, PassContext context)
        => RampTables.Integral(state.Colors, context.Working).Map(colors => Some(state.Layer.Over(input, new PixelPass.Generated(
            context.Extent, new ProceduralField.RampGradient(colors, context.Encoding, state.Kind, state.Placement.Frame(context.Extent), new Vector2(state.Width, state.Height))))));
}

internal sealed record CornerGradient(
    Unicolour TopLeft, Unicolour TopRight,
    Unicolour BottomRight, Unicolour BottomLeft, GeneratedLayer Layer)
    : IPixelStage<CornerGradient> {
    public static CornerGradient Default { get; } = new(
        new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d), new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), GeneratedLayer.Default);

    public static Fin<Option<PixelPass>> Pass(CornerGradient state, PixelPass input, PassContext context)
        => Some(state.Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.CornerColors(state.TopLeft, state.TopRight, state.BottomRight, state.BottomLeft, context.Encoding))));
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

    public static Fin<Option<PixelPass>> Pass(Grid state, PixelPass input, PassContext context)
        => state.Placement.Frame(context.Extent) switch {
            var frame => new BrickPattern(
                    state.Cell, state.Cell * state.Aspect, state.Offset, 2, 1f, 0, state.LineWidth.Share,
                    state.Feather.Map(feather => DistanceField.Band(feather, context.Extent)).IfNone(1f) / context.Extent.ShortSide)
                .Fitted(frame, context.Extent)
                .Map(lattice => Some(state.Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Grid(
                    state.Pattern, lattice, frame, state.LineColor, state.CellColor, state.AlternateColor, context.Encoding, NoiseStream.Grid.Seed(state.Seed)))))),
        };
}

internal sealed record Stripes(
    WaveProfile Profile, FieldPlacement Placement, ShortSideLength Wavelength, Angle Bend, float Phase, float Speed, Seq<RampStop> Colors, GeneratedLayer Layer, Timing Timing)
    : IPixelStage<Stripes> {
    public static Stripes Default { get; } = new(WaveProfile.Sine, FieldPlacement.Default, ShortSideLength.Create(float.Tau / 20f), Angle.Zero, 0f, 0f, RampStop.Grayscale, GeneratedLayer.Default, Timing.Default);

    public static Fin<Option<PixelPass>> Pass(Stripes state, PixelPass input, PassContext context)
        => from colors in RampTables.Levels(state.Colors, context.Working)
           let time = state.Timing.At(context).TotalSeconds
           let travel = state.Speed * time
           let start = (state.Phase % 1f) + (travel % 1d) + (double.FusedMultiplyAdd(state.Speed, time, -travel) % 1d)
           select Some(state.Layer.Over(input, new PixelPass.Generated(context.Extent, new ProceduralField.Stripes(
               colors, context.Encoding, state.Profile, state.Placement.Frame(context.Extent), state.Bend, state.Wavelength, (float)(start - double.Floor(start))))));
}
