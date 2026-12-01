using System.Numerics;
using Darkroom.Chain;
using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using UnitsNet;

namespace Darkroom.Catalog;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record ContrastGrade(float Amount, float Pivot, float Vibrance, float Saturation) : IPixelStage<ContrastGrade> {
    public static ContrastGrade Default { get; } = new(1f, 0f, 0f, 1f);

    public static Fin<Option<PixelPass>> Pass(ContrastGrade state, PixelPass input, PassContext context) =>
        (GradingPrimary.Neutral(GradingStyle.Linear) with {
            Contrast = new GradingRgbm(1f, 1f, 1f, state.Amount),
            Pivot = state.Pivot,
            Vibrance = state.Vibrance,
            Saturation = state.Saturation,
        }).Graded(GradingStyle.Linear, context.Working).Map(PixelPass (graded) => new PixelPass.Point(input, graded));
}

internal sealed record Levels(float Black, float White) : IPixelStage<Levels> {
    public static Levels Default { get; } = new(0f, 0f);

    public static IO<Levels> Auto(Func<Measurement, IO<MeasuredValue>> measure, Gamut working) =>
        from white in IO.lift(FrameStatistic.White.Quantile.ToFin(Fault.Of(DarkroomReason.Missing, FrameStatistic.White)))
        from measured in measure(new Measurement.Percentiles(0f, white, Some(working)))
        from read in IO.lift(Optional(measured as MeasuredValue.Levels).ToFin(Fault.Of(DarkroomReason.Invalid, measured)))
        select new Levels(read.Low, float.Log2(read.High - read.Low));

    public static Fin<Option<PixelPass>> Pass(Levels state, PixelPass input, PassContext context) =>
        state == Default ? None
            : Some<PixelPass>(new PixelPass.Point(input, new ColorTransform.Range(Some((state.Black, 0f)), Some((state.Black + float.Exp2(state.White), 1f)), Clamps: false)));
}

internal sealed record ChannelMixer(Vector3 Red, Vector3 Green, Vector3 Blue) : IPixelStage<ChannelMixer> {
    public static ChannelMixer Default { get; } = new(Vector3.UnitX, Vector3.UnitY, Vector3.UnitZ);

    public static Fin<Option<PixelPass>> Pass(ChannelMixer state, PixelPass input, PassContext context) =>
        state == Default ? None
            : Some<PixelPass>(new PixelPass.Point(input, new ColorTransform.Affine(Gamut.Columns(rgb => new Vector3(Vector3.Dot(state.Red, rgb), Vector3.Dot(state.Green, rgb), Vector3.Dot(state.Blue, rgb))))));
}

internal sealed record SelectiveColor(HueRange Range, Angle Shift, float Saturation, float Exposure) : IPixelStage<SelectiveColor> {
    public static SelectiveColor Default { get; } = new(HueRange.Open, Angle.Zero, 1f, 0f);

    public static Fin<Option<PixelPass>> Pass(SelectiveColor state, PixelPass input, PassContext context) =>
        state with { Range = Default.Range } == Default ? None
            : Some<PixelPass>(new PixelPass.Point(input, state.Range.Graded(GradingStyle.Linear, context.Working, (float)state.Shift.Revolutions, state.Saturation, state.Exposure)));
}

internal sealed record PointCurveGrade(GradingRgbCurve Curves, float PreserveHue) : IPixelStage<PointCurveGrade> {
    public static PointCurveGrade Default { get; } = new(GradingRgbCurve.Neutral(GradingStyle.Linear), 0f);

    public static Fin<Option<PixelPass>> Pass(PointCurveGrade state, PixelPass input, PassContext context) =>
        state.Curves.Graded(GradingStyle.Linear, state.PreserveHue).Map(PixelPass (graded) => new PixelPass.Point(input, graded));
}

internal sealed record ReferenceGamutCompression(Option<Gamut> Target, GamutCompression Compression) : IPixelStage<ReferenceGamutCompression> {
    public static ReferenceGamutCompression Default { get; } = new(None, GamutCompression.Reference);

    public static Fin<Option<PixelPass>> Pass(ReferenceGamutCompression state, PixelPass input, PassContext context) =>
        Some<PixelPass>(new PixelPass.Point(input, state.Compression.Within(context.Working, state.Target.IfNone(context.Working))));
}
