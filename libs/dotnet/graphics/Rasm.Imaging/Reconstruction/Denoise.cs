using System.ComponentModel;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Denoise(DenoiseQuality Quality = DenoiseQuality.High) : IEffect<Denoise> {
    public DenoisePasses Guides { get; init; } = DenoisePasses.AlbedoNormal;
    public GuidePrefilter Prefilter { get; init; } = GuidePrefilter.Accurate;

    [Description("Denoiser memory budget in MiB. Leave unset to use the device default")]
    public Option<uint> MemoryBudgetMiB { get; init; }

    [Description("Factor that brings the light near 1, measured in each picture when unset. Pictures cleaned in windows share one")]
    public Option<float> InputScale { get; init; }

    [Description("Largest image to filter before restoring fine detail. Leave unset to denoise at native resolution")]
    public Option<PixelExtent> Resolution { get; init; }

    public static Denoise Default { get; } = new(DenoiseQuality.Fast) {
        Prefilter = GuidePrefilter.Fast,
        Resolution = PixelExtent.Validated(PixelExtent.Reference.Width / 6, PixelExtent.Reference.Height / 6).ThrowIfFail(),
    };

    public EffectNeeds Needs => new() { OptionalGuides = Guides.Roles };

    public Option<EffectReach> Reach(EffectContext context)
        => InputScale.Filter(_ => Resolution.IsNone).Bind(_ => context.Denoiser).Bind(reach => reach(Guides.Roles.IsEmpty ? GuidePrefilter.None : Prefilter).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        PixelExtent size = Resolution.Map(context.Extent.Fitted).IfNone(context.Extent);
        Picture Scaled(Picture plane) => size == context.Extent ? plane : new Picture.Filtered(plane, new ImageFilter.Scale(size, Sampling.Linear));
        Picture Filtered() {
            Picture source = Scaled(input);
            HashMap<PlaneRole, Picture> found = context.Guides.Intersect(Guides.Roles);
            Option<DenoiseGuides<Picture>> guides = found.Find(PlaneRole.Albedo).Map(albedo =>
                new DenoiseGuides<Picture>(Scaled(albedo), found.Find(PlaneRole.Normal).Map(Scaled), Prefilter));
            Picture filtered = new Picture.Denoised(source, new DenoiseFilter<Picture>.Beauty(guides) {
                InputScale = InputScale.IfNone(size == context.Extent ? 0f : float.Exp2((float)-context.Exposure)),
            }, Quality) { MemoryBudgetMiB = MemoryBudgetMiB };
            return size == context.Extent ? filtered : new Picture.Filtered(input, new ImageFilter.Residual(source, filtered));
        }

        return context.Rendering ? Option<EffectResult>.None : Some<EffectResult>(Filtered());
    }
}

[SmartEnum<string>]
public sealed partial class DenoisePasses {
    public static readonly DenoisePasses Beauty = new("none", []);
    public static readonly DenoisePasses Albedo = new("albedo", [PlaneRole.Albedo]);
    public static readonly DenoisePasses AlbedoNormal = new("albedo-normal", [PlaneRole.Albedo, PlaneRole.Normal]);

    public Seq<PlaneRole> Roles { get; }
}
