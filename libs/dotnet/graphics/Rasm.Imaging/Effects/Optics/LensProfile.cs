using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Effects.Optics;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LensProfile(double Dispersion = 0.05d, [property: Range(0d, 1d)] float Fit = 0f) : IEffect<LensProfile> {
    public static LensProfile Default { get; } = new();

    public LensDistortion Lens { get; init; } = LensDistortion.Create(-0.05d, 0d, 0d, 0d, 0d);
    public LensDirection Direction { get; init; } = LensDirection.Distort;
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Clamp };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => (from camera in context.Camera
            from rendering in camera.Rectilinear
            where this is not { Lens: { K1: 0d, K2: 0d, P1: 0d, P2: 0d, K3: 0d }, Dispersion: 0d }
            select rendering)
            .Traverse(rendering => Dispersion switch {
                0d => Fin.Succ(input.Through(Map(rendering))),
                _ => CoordinateMap.Dispersed(context.Integration, Lens, Dispersion, lens => Varied(rendering, lens)).Map(PixelPass (samples) => new PixelPass.Warped(input, samples)),
            })
            .As();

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
