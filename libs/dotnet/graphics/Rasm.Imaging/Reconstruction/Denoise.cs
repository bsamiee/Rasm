using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Denoise(DenoiseQuality Quality = DenoiseQuality.High) : IEffect<Denoise> {
    public DenoisePasses Guides { get; init; } = DenoisePasses.AlbedoNormal;
    public GuidePrefilter Prefilter { get; init; } = GuidePrefilter.Accurate;

    public Option<uint> MemoryBudgetMiB { get; init; }

    public Option<float> InputScale { get; init; }

    [Range(1, 8)] public int Reduction { get; init; } = 1;

    public static Denoise Default { get; } = new(DenoiseQuality.Fast) { Prefilter = GuidePrefilter.Fast };

    public EffectNeeds Needs => new() { OptionalGuides = Guides.Roles };

    public Option<EffectReach> Reach(EffectContext context)
        => context.Denoiser.Bind(reach => reach(Guides.Roles.IsEmpty ? GuidePrefilter.None : Prefilter).ToOption()).Map(reach => reach * Reduction);

    public Option<Func<PixelReader, IRenderer, IO<Denoise>>> Measuring()
        => InputScale.IsSome ? None : Some<Func<PixelReader, IRenderer, IO<Denoise>>>((picture, _) => Scale(picture).Map(scale => this with { InputScale = scale }));

    private static IO<float> Scale(PixelReader picture)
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
    Beauty,

    Lightmap,

    DirectionalLightmap,

    Albedo,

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
    None,

    Fast,

    Accurate,
}

public sealed record DenoiseFilter<T>(DenoiseKind Kind = DenoiseKind.Beauty, DenoiseQuality Quality = DenoiseQuality.High) {
    public Option<(T Albedo, Option<T> Normal)> Guides { get; init; }

    public GuidePrefilter Prefilter { get; init; } = GuidePrefilter.Accurate;
    public DenoiseColorEncoding Encoding { get; init; } = DenoiseColorEncoding.HdrLinear;

    public float InputScale { get; init; }

    public Option<uint> MemoryBudgetMiB { get; init; }

    public IO<DenoiseFilter<TResult>> MapM<TResult>(Func<T, IO<TResult>> read)
        => Guides.TraverseM(held => from albedo in read(held.Albedo)
                                    from normal in held.Normal.TraverseM(read).As()
                                    select (albedo, normal)).As()
            .Map(guides => new DenoiseFilter<TResult>(Kind, Quality) {
                Guides = guides, Prefilter = Prefilter, Encoding = Encoding, InputScale = InputScale, MemoryBudgetMiB = MemoryBudgetMiB,
            });
}
