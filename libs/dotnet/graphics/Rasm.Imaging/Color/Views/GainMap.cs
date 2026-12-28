using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Color.Views;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class GainChannels {
    public static readonly GainChannels Rgb = new();
    public static readonly GainChannels Luminance = new();
}

public sealed record GainMap : IEffect<GainMap>, IDomains<GainMap> {
    public static GainMap Default { get; } = new();

    public static Seq<DomainRule<GainMap>> Domains { get; } = [
        DomainRule.Of(static (GainMap state) => state.Map, static _ => EffectFiles.Picture),
    ];

    [Description("Image holding normalized gain samples")]
    public Option<string> Map { get; init; }
    public GainChannels Channels { get; init; } = GainChannels.Rgb;
    public Vector3 MinimumLogGain { get; init; }
    public Vector3 MaximumLogGain { get; init; } = new(3f);
    public Vector3 Gamma { get; init; } = Vector3.One;
    public Vector3 StandardOffset { get; init; } = new(1f / 64f);
    public Vector3 AlternateOffset { get; init; } = new(1f / 64f);
    [Range(1f, float.MaxValue)] public float StandardHeadroom { get; init; } = 1f;
    [Range(1f, float.MaxValue)] public float AlternateHeadroom { get; init; } = 8f;

    [Description("Override the display headroom for a proof")]
    [Range(1f, float.MaxValue)] public Option<float> DisplayHeadroom { get; init; }

    public EffectNeeds Needs => new() { Images = Map.ToSeq() };

    private Fin<Unit> Valid
        => Fault.Unless(StandardHeadroom is >= 1f and < float.PositiveInfinity && AlternateHeadroom > StandardHeadroom && float.IsFinite(AlternateHeadroom)
            && Vector3.AllWhereAllBitsSet(
                Vector3.GreaterThanOrEqual(MinimumLogGain, new Vector3(-126f)) & Vector3.LessThanOrEqual(MaximumLogGain, new Vector3(126f))
                & Vector3.LessThanOrEqual(MinimumLogGain, MaximumLogGain)
                & Vector3.GreaterThan(Gamma, Vector3.Zero) & Vector3.IsFinite(Gamma) & Vector3.IsFinite(Vector3.One / Gamma)
                & Vector3.GreaterThanOrEqual(StandardOffset, Vector3.Zero) & Vector3.IsFinite(StandardOffset)
                & Vector3.GreaterThanOrEqual(AlternateOffset, Vector3.Zero) & Vector3.IsFinite(AlternateOffset)),
            ImagingReason.Range, this);

    public Fin<Picture> Encode(Picture standard, Picture alternate, Gamut gamut, PixelExtent extent)
        => Valid.Map(Picture (_) => new Picture.Generated(extent, new Finishing.EncodeGain(standard, alternate, this, gamut)));

    public Fin<Picture> Decode(Picture standard, Picture gain, float displayHeadroom, PixelExtent extent)
        => from valid in Valid
           from headroom in Fault.Unless(displayHeadroom is >= 1f and < float.PositiveInfinity, ImagingReason.Range, displayHeadroom)
           let low = double.Log2(StandardHeadroom)
           let weight = (float)double.Clamp((double.Log2(displayHeadroom) - low) / (double.Log2(AlternateHeadroom) - low), 0d, 1d)
           select weight is 0f ? standard : new Picture.Generated(extent, new Finishing.DecodeGain(standard, gain, this, weight));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Map.Traverse(path =>
            from map in context.Image(path)
            let headroom = DisplayHeadroom.IfNone(() => (float)(context.Display.Peak.Nits.ToDouble() / DisplayDevice.Srgb.Peak.Nits.ToDouble()))
            let light = context.Decoded(input)
            from adjusted in Decode(light, Picture.Of(map), headroom, context.Extent)
            select ReferenceEquals(light, adjusted) ? Option<EffectResult>.None
                : Some<EffectResult>(context.Encoded(adjusted)))
            .As().Map(static result => result.Flatten());
}
