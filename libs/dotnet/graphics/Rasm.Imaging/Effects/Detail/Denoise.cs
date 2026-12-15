using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects.Detail;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Denoise(DenoiseQuality Quality = DenoiseQuality.High) : IEffect<Denoise> {
    public DenoisePasses Guides { get; init; } = DenoisePasses.AlbedoNormal;
    public GuidePrefilter Prefilter { get; init; } = GuidePrefilter.Accurate;

    public static Denoise Default { get; } = new();

    public EffectNeeds Needs => new() { Guides = Guides.Roles };

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => context.Rendering switch {
            true => Option<PixelPass>.None,
            false => Some<PixelPass>(new PixelPass.Denoised(
                input,
                new DenoiseFilter.Beauty(Guides.Roles.Find(static role => role == GuideRole.Albedo).Bind(role => context.Guides.Find(role)).Map(albedo => Prefilter.Cleaned(
                    new DenoiseGuides(albedo, Guides.Roles.Find(static role => role == GuideRole.Normal).Bind(role => context.Guides.Find(role)), Clean: false), Quality))),
                Quality)),
        };
}

[SmartEnum<string>]
public sealed partial class DenoisePasses {
    public static readonly DenoisePasses Beauty = new("none", []);
    public static readonly DenoisePasses Albedo = new("albedo", [GuideRole.Albedo]);
    public static readonly DenoisePasses AlbedoNormal = new("albedo-normal", [GuideRole.Albedo, GuideRole.Normal]);

    public Seq<GuideRole> Roles { get; }
}

[SmartEnum<string>]
public sealed partial class GuidePrefilter {
    public static readonly GuidePrefilter Off = new("off", static (guides, _) => guides with { Clean = true });
    public static readonly GuidePrefilter Fast = new("fast", static (guides, _) => guides);
    public static readonly GuidePrefilter Accurate = new("accurate", static (guides, quality) => guides.Prefiltered(quality));

    [UseDelegateFromConstructor]
    public partial DenoiseGuides Cleaned(DenoiseGuides guides, DenoiseQuality quality);
}
