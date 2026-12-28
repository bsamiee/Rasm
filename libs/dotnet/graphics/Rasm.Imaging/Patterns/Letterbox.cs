using System.ComponentModel;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Letterbox(ShapeStyle Style, int Seed = 0) : IEffect<Letterbox> {
    public static Letterbox Default { get; } =
        new(ShapeStyle.Default with { Fill = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d), Inverted = true }) { Aspect = Factor.Clamped(2.39f) };

    public static Letterbox FilmGate { get; } = Default with {
        Aspect = None,
        Inset = ShortSideLength.Create(PixelExtent.Reference.Share(40d)),
        Radius = ShortSideLength.Create(PixelExtent.Reference.Share(40d)),
        Style = Default.Style with {
            Feather = ShortSideLength.Create(PixelExtent.Reference.Share(10d / 3d * double.Sqrt(double.Tau))),
            Roughness = ShortSideLength.Create(PixelExtent.Reference.Share(6d)),
        },
    };

    [Description("Width over height of the window, the frame's own when none")]
    public Option<Factor> Aspect { get; init; }

    [Description("Margin between the frame's edges and the window")]
    public Option<ShortSideLength> Inset { get; init; }

    [Description("Corner radius of the window, up to its shorter half")]
    public Option<ShortSideLength> Radius { get; init; }

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Vector2 frame = new Vector2(context.Canvas.Width, context.Canvas.Height) / context.Canvas.ShortSide;
        Vector2 half = Aspect.Map(static aspect => (float)aspect).Map(aspect => Vector2.Min(frame, new Vector2(frame.Y * aspect, frame.X / aspect))).IfNone(frame) / 2f - new Vector2(Inset.Share);
        return Style.Painted(Vector2.GreaterThanAll(half, Vector2.Zero) ? DistanceField.Shape.Box(half, float.Min(Radius.Share / float.Min(half.X, half.Y), 1f)) : new DistanceField.Empty(),
            context.Canvas, context.Seeded(Seed)).Map(colors => Some<EffectResult>(new EffectResult.Layer(context.Painted(colors))));
    }
}
