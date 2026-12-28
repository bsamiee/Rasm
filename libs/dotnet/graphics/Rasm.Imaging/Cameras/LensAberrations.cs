using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LensProfile([property: Usual(0d, 0.15d)] double Dispersion = 0.05d, [property: Range(0d, 1d)] float Fit = 0f) : IEffect<LensProfile> {
    public static LensProfile Default { get; } = new();

    [Description("Power of the distance from the axis by which dispersion grows, 2 as in most lenses")]
    [Range(0f, 8f), Usual(1d, 6d)]
    public float Order { get; init; } = 2f;
    public LensDistortion Lens { get; init; } = LensDistortion.Create(-0.05d, 0d, 0d, 0d, 0d);
    public LensDirection Direction { get; init; } = LensDirection.Distort;

    [Description("Width an anamorphic lens takes in over that of a round one, 1 for round glass, along which it distorts less")]
    [Range(0.5d, 2d)] public float Squeeze { get; init; } = 1f;
    public Sampler Sampler { get; init; } = new(Sampling.Linear, WrapMode.Clamp, WrapMode.Clamp);

    public bool Idle => this is { Dispersion: 0d, Lens: { K1: 0d, K2: 0d, P1: 0d, P2: 0d, K3: 0d } };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Fault.Unless(double.IsFinite(Dispersion) && Order is >= 0f and <= 8f && Fit is >= 0f and <= 1f && Squeeze is >= 0.5f and <= 2f, ImagingReason.Range, (Dispersion, Order, Fit, Squeeze))
            .Map(_ => context.Camera.Bind(static camera => camera.Rectilinear)
                .Bind(rendering => new Warp(Map(rendering)) { Sampler = Sampler, Fringe = Dispersion is 0d ? None : Some(Fringe(rendering)) }.Result));

    [Description("Way between the picture a perfect lens gives and the one this lens gives")]
    public WarpMap.Lens Map(Projection.Rectilinear rendering) {
        Projection.Rectilinear distorted = rendering with { Window = rendering.Window.Scaled(new Vector2(1f / Squeeze, 1f)), Distortion = Lens };
        (Projection output, Projection input) = Direction.Paired(distorted, new Projection.Fitted(distorted, Fit));
        return new WarpMap.Lens(output, input, Quaternion.Identity);
    }

    private (float Amount, float Power, Vector2 Axis) Fringe(Projection.Rectilinear rendering) {
        ViewWindow window = rendering.Window;
        double reach = rendering.Extent.ShortSide * window.Size.X / rendering.Extent.Width / 2d;
        return ((float)(Direction.Outward * Dispersion / 4d * double.Pow(reach, Order)), Order,
            new Vector2(0.5f - window.Center.X / window.Size.X, 0.5f + window.Center.Y / window.Size.Y));
    }
}

[SmartEnum<string>]
public sealed partial class LensDirection {
    public static readonly LensDirection Distort = new(
        JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Distort)), outward: 1, static (distorted, fitted) => (distorted, fitted));
    public static readonly LensDirection Undistort = new(
        JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Undistort)), outward: -1, static (distorted, fitted) => (fitted, distorted));

    [Description("Way red is read from under positive dispersion, 1 away from the axis and -1 toward it")]
    public int Outward { get; }

    [UseDelegateFromConstructor]
    public partial (Projection Output, Projection Input) Paired(Projection distorted, Projection fitted);
}

public sealed record AxialAberration : IEffect<AxialAberration>, IDomains<AxialAberration> {
    public static Seq<DomainRule<AxialAberration>> Domains { get; } = [
        DomainRule.Of(static (AxialAberration state) => state.Radius.Value, static _ => Scale.Free.Above(0d) with { Usual = Some((0d, 0.04d)) }),
    ];

    public static AxialAberration Default { get; } = new();

    public Varying<ShortSideLength> Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(20d));
    public Iris Aperture { get; init; } = Defocus.Default.Aperture;
    [Range(0d, 1d)] public float Red { get; init; } = 0.5f;
    [Range(0d, 1d)] public float Green { get; init; }
    [Range(0d, 1d)] public float Blue { get; init; } = 1f;

    bool IEffect<AxialAberration>.Idle => (float)Radius.Value is 0f || Aperture.Obstruction is 1f;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Varied(input, Radius)
            .Bind(radius => Bokeh.Uniform(input, context.Extent, new BokehShape(Aperture), radius, WrapMode.Clamp, new Vector4(Red, Green, Blue, 0f)))
            .Map(static pass => Some<EffectResult>(pass));
}
