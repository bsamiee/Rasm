using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.UI.Editing.Values;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Vignette : IEffect<Vignette> {
    public sealed record Natural : Vignette;

    public sealed record Outline(
        [property: Range(0f, 2f)] float Width = 0.8f,
        [property: Range(0f, 2f)] float Height = 0.8f,
        [property: Description("0 draws a rectangle, 1 an ellipse"), Range(0f, 1f)] float Roundness = 1f) : Vignette {
        public UnitPoint Center { get; init; } = UnitPoint.Center;
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.2f * float.Sqrt(float.Tau) / 3f);
        public Unicolour Pull { get; init; } = new(ColourSpace.RgbLinear, 0d);
    }

    public static Vignette Default { get; } = new Natural();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => this switch {
            Natural => context.Camera.Bind(static camera => camera.Rectilinear).Map(PixelPass (lens) =>
                new PixelPass.Positional(input, new PositionalOperation.Pull(new SignalLight(Vector4.UnitW, context.Signal.Encode), new PullField.Illumination(lens)))),
            Outline outline => Some<PixelPass>(new PixelPass.Positional(input, new PositionalOperation.Pull(
                context.Encoded(outline.Pull),
                new PullField.Coverage(
                    new DistanceField.Placed(
                        new DistanceField.Box(context.Extent.Point(new Vector2(outline.Width, outline.Height) / 2f), outline.Roundness), context.Extent.Point(outline.Center.Vector), Angle.Zero),
                    DistanceField.Band(outline.Feather, context.Extent))))),
        };
}
