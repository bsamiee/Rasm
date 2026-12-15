using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CameraShake : IEffect<CameraShake> {
    public ShutterMotion Motion { get; init; } = ShutterMotion.Default;
    public Resampling Resampling { get; init; } = Resampling.Default with { Wrap = WrapMode.Periodic };

    public static CameraShake Default { get; } = new();

    public EffectNeeds Needs => (AffineTransform.Default with { Motion = Motion }).Needs;

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) => (AffineTransform.Default with { Motion = Motion, Resampling = Resampling }).Pass(input, context);
}
