using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using UnitsNet;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Vignette : IEffect<Vignette> {
    public sealed record Natural : Vignette {
        [Description("Scale on the squared slope of a ray, with 1 for the calibrated lens")]
        [Range(0d, double.PositiveInfinity)][Usual(0d, 2d)] public float SlopeScale { get; init; } = 1f;
    }

    public sealed record Outline(
        [property: Range(0f, 2f)][property: Usual(0.2d, 1.4d)] float Width = 0.8f,
        [property: Range(0f, 2f)][property: Usual(0.2d, 1.4d)] float Height = 0.8f,
        [property: Description("Corner radius as a share of the shorter half-extent")][property: Range(0f, 1f)] float Roundness = 1f) : Vignette, IDomains<Outline> {
        public static Seq<DomainRule<Outline>> Domains { get; } = [
            DomainRule.Of(static (Outline state) => state.Roundness,
                static state => state.Elliptical ? Scale.Percent.Within(state.Roundness, state.Roundness) : Scale.Percent),
        ];

        public bool Elliptical { get; init; }
        public UnitPoint Center { get; init; } = UnitPoint.Center;
        [Unit(RatioUnit.DecimalFraction)][Range(0d, double.PositiveInfinity)][Usual(0d, 0.5d)] public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.2f * float.Sqrt(float.Tau) / 3f);
        public Unicolour Pull { get; init; } = new(ColourSpace.RgbLinear, 0d);

        public Fin<DistanceField.Placed> Boundary(PixelExtent canvas) {
            Vector2 half = canvas.Point(new Vector2(Width, Height) / 2f);
            Fin<DistanceField.Shape> outline = Elliptical && half is { X: > 0f, Y: > 0f }
                ? ShapePrimitive.Default.Sized(half)
                : DistanceField.Shape.Box(half, Elliptical ? 0f : Roundness);
            return outline.Map(shape => new DistanceField.Placed(shape, canvas.Point(Center.Vector), Angle.Zero));
        }
    }

    public static Vignette Default { get; } = new Natural();
    [Description("Share of highlight detail protected from the vignette")]
    [Range(0d, 1d)] public float Highlights { get; init; }

    public Option<EffectReach> Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from pull in this switch {
            Natural natural => context.Camera.Traverse(_ => context.WholeView).As().Map(seen => seen.Bind(static camera => camera.Rectilinear)
                .Map(lens => new VignettePull(new SignalLight(Vector4.UnitW, context.Signal.Encode), new PullField.Illumination(lens, natural.SlopeScale), Highlights))),
            Outline outline => outline.Boundary(context.Canvas).Map(boundary => Some(new VignettePull(
                context.Encoded(outline.Pull), new PullField.Coverage(boundary, DistanceField.Band(outline.Feather, context.Canvas)), Highlights))),
        }
           select pull.Map(EffectResult (step) => new Picture.Positional(input, step) { Window = context.Window });
}

public sealed record VignettePull(SignalLight Color, PullField Field, float Highlights) : PositionalOperation;

public closed record PullField {
    public sealed record Illumination(LensProjection.Rectilinear Lens, float Reach) : PullField;
    public sealed record Coverage(DistanceField Field, float Band) : PullField;
}
