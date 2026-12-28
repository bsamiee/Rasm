using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GradientMapping(ColorRamp Ramp) : IEffect<GradientMapping> {
    public static GradientMapping Default { get; } = new(Ramps.Grayscale);

    public static EffectLook<GradientMapping> Thermal { get; } =
        new(nameof(Thermal), new GradientMapping(new ColorRamp.Smooth(Seq(
            new Unicolour(ColourSpace.Rgb, 0.05d, 0.08d, 0.35d), new Unicolour(ColourSpace.Rgb, 0.1d, 0.55d, 0.78d),
            new Unicolour(ColourSpace.Rgb, 0.95d, 0.62d, 0.12d), new Unicolour(ColourSpace.Rgb, 1d, 0.96d, 0.85d))
            .Zip(Fraction.Partition(4), static (color, at) => new RampStop(color, at)))));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Ramp(Ramp).Map(table => EffectResult.Graded(input, ColorTransform.Of([
            context.Signal.Decode, new ColorTransform.Ramp(table, context.Working, ColorTransform.Of([])), context.Signal.Encode])));
}
