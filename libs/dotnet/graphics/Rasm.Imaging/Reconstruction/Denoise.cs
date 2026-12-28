using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Cleans the grain of a rendered view by a trained network, which its colors and normals guide. The noise of a camera or a film is for NoiseRemoval")]
public sealed record Denoise(DenoiseQuality Quality = DenoiseQuality.High) : IEffect<Denoise> {
    public DenoisePasses Guides { get; init; } = DenoisePasses.AlbedoNormal;
    public GuidePrefilter Prefilter { get; init; } = GuidePrefilter.Accurate;

    [Description("Denoiser memory budget in MiB. Leave unset to use the device default")]
    public Option<uint> MemoryBudgetMiB { get; init; }

    [Description("Factor that brings the light near 1. Measured in each picture when unset")]
    public Option<float> InputScale { get; init; }

    [Description("Times the picture is made smaller each way before it is cleaned. Its fine detail is averaged with what lies beside it and put back. 1 cleans every pixel, and more takes less time")]
    [Range(1, 8)] public int Reduction { get; init; } = 1;

    public static Denoise Default { get; } = new(DenoiseQuality.Fast) { Prefilter = GuidePrefilter.Fast };

    public EffectNeeds Needs => new() { OptionalGuides = Guides.Roles };

    public Option<EffectReach> Reach(EffectContext context)
        => context.Denoiser.Bind(reach => reach(Guides.Roles.IsEmpty ? GuidePrefilter.None : Prefilter).ToOption()).Map(reach => reach * Reduction);

    public Option<Func<PixelStream, IRenderer, IO<Denoise>>> Measuring()
        => InputScale.IsSome ? None : Some<Func<PixelStream, IRenderer, IO<Denoise>>>((picture, _) => Scale(picture).Map(scale => this with { InputScale = scale }));

    [Description("Factor that brings a picture to middle gray, by the log mean of blocks of 16 pixels as the denoiser takes it from a picture in one piece")]
    private static IO<float> Scale(PixelStream picture)
        => from size in IO.lift(PixelExtent.Validated((picture.Extent.Width + 15) / 16, (picture.Extent.Height + 15) / 16))
           from blocks in IO.lift(picture.Reduced(size))
           from means in blocks.Read(blocks.Window)
           let luminance = picture.Content.Encoding.Map(static stated => stated.Gamut).IfNone(Gamut.StandardRgb).Luminance
           select (float)double.Exp2(-Enumerable.Range(0, size.Width * size.Height).Select(index => Vector3.Dot(luminance, means[index].AsVector3()))
               .Where(static mean => mean is > 1e-8f and < float.PositiveInfinity).Select(static mean => double.Log2(mean / Metering.MiddleGray)).DefaultIfEmpty().Average());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        HashMap<PlaneRole, Picture> found = context.Guides.Intersect(Guides.Roles);
        return context.Rendering ? Option<EffectResult>.None
            : context.Smaller(input, Reduction, smaller => new Picture.Denoised(smaller(input), new DenoiseFilter<Picture>(DenoiseKind.Beauty, Quality) {
                Guides = found.Find(PlaneRole.Albedo).Map(albedo => (smaller(albedo), found.Find(PlaneRole.Normal).Map(smaller))), Prefilter = Prefilter, MemoryBudgetMiB = MemoryBudgetMiB,
                InputScale = InputScale.IfNone(0f),
            })).Map(static cleaned => Some<EffectResult>(cleaned));
    }
}

[SmartEnum<string>]
public sealed partial class DenoisePasses {
    public static readonly DenoisePasses Beauty = new("none", []);
    public static readonly DenoisePasses Albedo = new("albedo", [PlaneRole.Albedo]);
    public static readonly DenoisePasses AlbedoNormal = new("albedo-normal", [PlaneRole.Albedo, PlaneRole.Normal]);

    public Seq<PlaneRole> Roles { get; }
}

public enum DenoiseKind {
    [Description("Light of a finished view, which alone takes guides and an encoding")]
    Beauty,

    [Description("Light gathered over the surfaces of a scene")]
    Lightmap,

    [Description("Directions stored beside a lightmap, from -1 to 1")]
    DirectionalLightmap,

    [Description("Color of surfaces without their light")]
    Albedo,

    [Description("Normals, from -1 to 1")]
    Normal,
}

public enum DenoiseQuality {
    Fast,
    Balanced,
    High,
}

public enum DenoiseColorEncoding {
    HdrLinear,
    LdrLinear,
    LdrSrgb,
}

public enum GuidePrefilter {
    [Description("The guides hold no noise")]
    None,

    [Description("Cleaned together with the picture")]
    Fast,

    [Description("Cleaned on their own before the picture, which costs a filter each")]
    Accurate,
}

public sealed record DenoiseFilter<T>(DenoiseKind Kind = DenoiseKind.Beauty, DenoiseQuality Quality = DenoiseQuality.High) {
    [Description("Color and normals of the surfaces in the picture, which keep edges and patterns the light hides")]
    public Option<(T Albedo, Option<T> Normal)> Guides { get; init; }

    public GuidePrefilter Prefilter { get; init; } = GuidePrefilter.Accurate;
    public DenoiseColorEncoding Encoding { get; init; } = DenoiseColorEncoding.HdrLinear;

    [Description("Factor that brings the light near 1, 0 to measure it in the picture")]
    public float InputScale { get; init; }

    [Description("Most memory to take beside the pictures in MiB, unset for the choice of the denoiser")]
    public Option<uint> MemoryBudgetMiB { get; init; }

    public IO<DenoiseFilter<U>> MapM<U>(Func<T, IO<U>> read)
        => Guides.TraverseM(held => from albedo in read(held.Albedo)
                                    from normal in held.Normal.TraverseM(read).As()
                                    select (albedo, normal)).As()
            .Map(guides => new DenoiseFilter<U>(Kind, Quality) {
                Guides = guides, Prefilter = Prefilter, Encoding = Encoding, InputScale = InputScale, MemoryBudgetMiB = MemoryBudgetMiB,
            });
}
