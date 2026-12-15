using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Values;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Patterns;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Letterbox(ShapeStyle Style, GeneratedLayer Layer, int Seed = 0) : IEffect<Letterbox> {
    public static Letterbox Default { get; } =
        new(ShapeStyle.Default with { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Inverted = true }, GeneratedLayer.Default) { Aspect = Factor.Validated(2.39f).ThrowIfFail() };

    public static Letterbox FilmGate { get; } = Default with {
        Aspect = None,
        Inset = ShortSideLength.Of(40d, PixelExtent.Reference),
        Radius = ShortSideLength.Of(40d, PixelExtent.Reference),
        Style = Default.Style with {
            Feather = ShortSideLength.Of(10d / 3d * double.Sqrt(double.Tau), PixelExtent.Reference),
            Roughness = ShortSideLength.Of(6d, PixelExtent.Reference),
        },
    };

    [Description("Width over height of the window, the frame's own when none")]
    public Option<Factor> Aspect { get; init; }

    [Description("Margin between the frame's edges and the window")]
    public Option<ShortSideLength> Inset { get; init; }

    [Description("Corner radius of the window, up to its shorter half")]
    public Option<ShortSideLength> Radius { get; init; }

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) {
        Vector2 frame = new Vector2(context.Extent.Width, context.Extent.Height) / context.Extent.ShortSide;
        return Some(Layer.Over(input, Style.Layer(
            (Aspect.Map(static aspect => (float)aspect).Map(aspect => Vector2.Min(frame, new Vector2(frame.Y * aspect, frame.X / aspect))).IfNone(frame) / 2f - new Vector2(Inset.Share)) switch {
                var half when Vector2.GreaterThanAll(half, Vector2.Zero) => new DistanceField.Box(half, float.Min(Radius.Share / float.Min(half.X, half.Y), 1f)),
                _ => new DistanceField.Empty(),
            },
            context,
            Seed)));
    }
}
