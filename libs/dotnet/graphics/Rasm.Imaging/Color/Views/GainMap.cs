using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Color.Views;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GainMap : IEffect<GainMap>, IDomains<GainMap> {
    public static GainMap Default { get; } = new();

    public static Seq<DomainRule<GainMap>> Domains { get; } = [
        DomainRule.Of(static (GainMap state) => state.Map, static _ => EffectFiles.Picture),
    ];

    [Description("Image holding normalized gain samples")]
    public Option<string> Map { get; init; }
    [Description("One sample for each channel. Off, a shared sample measured from luminance")]
    public bool PerChannel { get; init; } = true;
    [Description("Apply each channel’s gains, gamma and offsets to a shared sample. Off, all three use the first channel’s settings")]
    public bool ChannelMetadata { get; init; }
    public Vector3 MinimumLogGain { get; init; }
    public Vector3 MaximumLogGain { get; init; } = new(3f);
    public Vector3 Gamma { get; init; } = Vector3.One;
    public Vector3 StandardOffset { get; init; } = new(1f / 64f);
    public Vector3 AlternateOffset { get; init; } = new(1f / 64f);
    [Description("Headroom of the base picture. Above the alternate headroom the base is the brighter picture and gains are subtracted")]
    [Range(1f, float.MaxValue)] public float StandardHeadroom { get; init; } = 1f;
    [Range(1f, float.MaxValue)] public float AlternateHeadroom { get; init; } = 8f;

    [Description("Override the display headroom for a proof")]
    [Range(1f, float.MaxValue)] public Option<float> DisplayHeadroom { get; init; }

    public EffectNeeds Needs => new() { Images = Map.ToSeq() };

    private Fin<Unit> Valid
        => Fault.Unless(StandardHeadroom is >= 1f and < float.PositiveInfinity && AlternateHeadroom is >= 1f and < float.PositiveInfinity && !StandardHeadroom.Equals(AlternateHeadroom)
            && Vector3.AllWhereAllBitsSet(
                Vector3.GreaterThanOrEqual(MinimumLogGain, new Vector3(-126f)) & Vector3.LessThanOrEqual(MaximumLogGain, new Vector3(126f))
                & Vector3.LessThanOrEqual(MinimumLogGain, MaximumLogGain)
                & Vector3.GreaterThan(Gamma, Vector3.Zero) & Vector3.IsFinite(Gamma) & Vector3.IsFinite(Vector3.One / Gamma)
                & Vector3.GreaterThanOrEqual(StandardOffset, Vector3.Zero) & Vector3.IsFinite(StandardOffset)
                & Vector3.GreaterThanOrEqual(AlternateOffset, Vector3.Zero) & Vector3.IsFinite(AlternateOffset)),
            ImagingReason.Range, this);

    public Fin<Picture> Encode(Picture standard, Picture alternate, Gamut gamut, PixelExtent extent)
        => Valid.Map(Picture (_) => new Picture.Generated(extent, new GainMapEncoding(standard, alternate, this, gamut)));

    [Description("The base picture adjusted for a display. The map covers the whole picture even when the base is a window")]
    public Fin<Picture> Decode(Picture standard, Picture gain, float displayHeadroom, PixelExtent extent, Option<(PixelExtent Extent, Point Origin)> window = default)
        => from valid in Valid
           from headroom in Fault.Unless(displayHeadroom is >= 1f and < float.PositiveInfinity, ImagingReason.Range, displayHeadroom)
           let start = double.Log2(StandardHeadroom)
           let weight = (float)double.Clamp((double.Log2(displayHeadroom) - start) / (double.Log2(AlternateHeadroom) - start), 0d, 1d)
           select weight is 0f ? standard : new Picture.Generated(extent, new GainMapDecoding(standard, gain, this, weight) { Window = window });

    public Option<EffectReach> Reach(EffectContext context)
        => context.Reads.Bind(reads => reads(new GainMapDecoding(new Picture.Frame(), new Picture.Frame(), this, 1f) { Window = context.Window }).ToOption());

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Map.Traverse(path =>
            from map in context.Image(path)
            let headroom = DisplayHeadroom.IfNone(context.Display.Headroom)
            let light = context.Decoded(input)
            from adjusted in Decode(light, Picture.Of(map), headroom, context.Extent, context.Window)
            select ReferenceEquals(light, adjusted) ? Option<EffectResult>.None
                : Some<EffectResult>(context.Encoded(adjusted)))
            .As().Map(static result => result.Flatten());
}

public sealed record GainMapEncoding(Picture Standard, Picture Alternate, GainMap Map, Gamut Gamut) : PictureGenerator;

public sealed record GainMapDecoding(Picture Standard, Picture Gain, GainMap Map, float Weight) : PictureGenerator {
    [Description("Size of the whole picture, which the map lies over, and the first pixel of this part in it")]
    public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
}
