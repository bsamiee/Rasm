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
using Wacton.Unicolour;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Vignette : IEffect<Vignette> {
    public sealed record Natural : Vignette, IDomains<Natural> {
        public static Seq<DomainRule<Natural>> Domains { get; } = [
            DomainRule.Of(static (Natural state) => state.Reach, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 2d)) }),
        ];

        [Description("Scale on the squared slope of a ray, with 1 for the calibrated lens")]
        [Range(0d, double.PositiveInfinity)] public float Reach { get; init; } = 1f;
    }

    public sealed record Outline(
        [property: Range(0f, 2f)] float Width = 0.8f,
        [property: Range(0f, 2f)] float Height = 0.8f,
        [property: Description("Corner radius as a share of the shorter half-extent")][property: Range(0f, 1f)] float Roundness = 1f) : Vignette, IDomains<Outline> {
        public static Seq<DomainRule<Outline>> Domains { get; } = [
            DomainRule.Of(static (Outline state) => state.Width, static _ => Scale.Free.Within(0d, 2d) with { Usual = Some((0.2d, 1.4d)) }),
            DomainRule.Of(static (Outline state) => state.Height, static _ => Scale.Free.Within(0d, 2d) with { Usual = Some((0.2d, 1.4d)) }),
            DomainRule.Of(static (Outline state) => state.Feather, static _ => Scale.Percent with { High = double.PositiveInfinity, Usual = Some((0d, 0.5d)) }),
            DomainRule.Of(static (Outline state) => state.Roundness,
                static state => state.Elliptical ? Scale.Percent.Within(state.Roundness, state.Roundness) : Scale.Percent),
        ];

        public bool Elliptical { get; init; }
        public UnitPoint Center { get; init; } = UnitPoint.Center;
        public ShortSideLength Feather { get; init; } = ShortSideLength.Create(0.2f * float.Sqrt(float.Tau) / 3f);
        public Unicolour Pull { get; init; } = new(ColourSpace.RgbLinear, 0d);

        public Fin<DistanceField.Placed> Boundary(PixelExtent canvas) {
            Vector2 half = canvas.Point(new Vector2(Width, Height) / 2f);
            Fin<DistanceField> field = Elliptical && half is { X: > 0f, Y: > 0f }
                ? DistanceField.Ellipse.Validated(half, 2f).Map<DistanceField>(static ellipse => ellipse)
                : new DistanceField.Box(half, Elliptical ? 0f : Roundness);
            return field.Map(shape => new DistanceField.Placed(shape, canvas.Point(Center.Vector), Angle.Zero));
        }
    }

    public static Vignette Default { get; } = new Natural();
    [Description("Share of highlight detail protected from the vignette")]
    [Range(0d, 1d)] public float Highlights { get; init; }

    Option<EffectReach> IEffect<Vignette>.Reach(EffectContext context) => new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from valid in Fault.Unless(
               Highlights is >= 0f and <= 1f && this switch {
                   Natural natural => natural.Reach is >= 0f and < float.PositiveInfinity,
                   Outline outline => outline.Width is >= 0f and < float.PositiveInfinity
                       && outline.Height is >= 0f and < float.PositiveInfinity && (outline.Elliptical || outline.Roundness is >= 0f and <= 1f),
               },
               ImagingReason.Range, this)
           let canvas = context.Canvas
           let origin = context.Window.Map(static region => new Vector2(region.Origin.X, region.Origin.Y)).IfNone(Vector2.Zero)
           from pull in this switch {
               Natural natural => context.Camera.Bind(static camera => camera.Rectilinear)
                   .Map(lens => new PositionalOperation.Pull(new SignalLight(Vector4.UnitW, context.Signal.Encode), new PullField.Illumination(lens, natural.Reach), Highlights)),
               Outline outline => outline.Boundary(canvas).Map(boundary => Some(new PositionalOperation.Pull(
                   context.Encoded(outline.Pull),
                   new PullField.Coverage(boundary with { Center = boundary.Center - origin }, DistanceField.Band(outline.Feather, canvas)), Highlights))),
           }
           select pull.Map(EffectResult (step) => new Picture.Positional(input, step));
}
