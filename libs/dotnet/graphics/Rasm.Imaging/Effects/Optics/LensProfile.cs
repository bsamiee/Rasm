using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Effects.Warping;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;

namespace Rasm.Imaging.Effects.Optics;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LensProfile(double Dispersion = 0.05d, [property: Range(0d, 1d)] float Fit = 0f) : IEffect<LensProfile>, IDomains<LensProfile> {
    public static Seq<DomainRule<LensProfile>> Domains { get; } = [
        DomainRule.Of(static (LensProfile state) => state.Dispersion, static _ => Scale.Free with { Usual = Some((0d, 0.15d)) }),
    ];

    public static LensProfile Default { get; } = new();

    [Description("Radial order of dispersion, 2 for the first coefficient, 4 for the second or 6 for the third")]
    public int Order { get; init; } = 2;
    public LensDistortion Lens { get; init; } = LensDistortion.Create(-0.05d, 0d, 0d, 0d, 0d);
    public LensDirection Direction { get; init; } = LensDirection.Distort;
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => (from camera in context.Camera
            from rendering in camera.Rectilinear
            where this is not { Lens: { K1: 0d, K2: 0d, P1: 0d, P2: 0d, K3: 0d }, Dispersion: 0d }
            select rendering)
            .Traverse(rendering => {
                Vector2 corner = Vector2.Abs(rendering.Window.Center) + rendering.Window.Size / 2f;
                Vector2 pixels = corner / rendering.Window.Size * new Vector2(rendering.Extent.Width, rendering.Extent.Height);
                double sweep = pixels.Length() * double.Pow(corner.Length(), Order) * double.Abs(Dispersion) / 4d;
                int samples = int.Max(1, int.Min(context.Samples, int.CreateSaturating(double.Ceiling(sweep / 2d))));
                return Dispersion is 0d
                    ? Seq(new WarpSample(Map(rendering), Vector4.One))
                    : CoordinateMap.Dispersed((context with { Samples = samples }).Integration, Lens, Dispersion, Order, lens => Varied(rendering, lens));
            })
            .As()
            .Map(static moved => moved.Map(EffectResult (samples) => new EffectResult.Movement(samples)));

    public CoordinateMap Map(Projection.Rectilinear rendering) => Varied(rendering, Lens);

    private CoordinateMap.Reprojection Varied(Projection.Rectilinear rendering, LensDistortion lens) {
        (Projection output, Projection input) = Direction.Paired(rendering with { Distortion = lens }, new Projection.Fitted(rendering with { Distortion = Lens }, Fit));
        return new CoordinateMap.Reprojection(output, input, Quaternion.Identity, Resampling.Sampling, Resampling.Edges);
    }
}

[SmartEnum<string>]
public sealed partial class LensDirection {
    public static readonly LensDirection Distort = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Distort)), static (distorted, fitted) => (distorted, fitted));
    public static readonly LensDirection Undistort = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Undistort)), static (distorted, fitted) => (fitted, distorted));

    [UseDelegateFromConstructor]
    public partial (Projection Output, Projection Input) Paired(Projection distorted, Projection fitted);
}
