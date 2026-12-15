using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Values;

namespace Rasm.Imaging.Effects.Patterns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GradientFill(GradientKind Kind, FieldPlacement Placement, ShortSideLength Width, ShortSideLength Height, ColorRamp Colors, GeneratedLayer Layer)
    : IEffect<GradientFill> {
    public static GradientFill Default { get; } =
        new(GradientKind.Linear, FieldPlacement.Default, ShortSideLength.Create(0.5f), ShortSideLength.Create(0.5f), Ramps.Grayscale, GeneratedLayer.Default);

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => RampTable.Integral(Colors, context.Working).Map(colors => Some(Layer.Over(input, new PixelPass.Generated(
            context.Extent, new ProceduralField.RampGradient(colors, context.Encoding, Kind, Placement.Frame(context.Extent), new Vector2(Width, Height))))));
}
