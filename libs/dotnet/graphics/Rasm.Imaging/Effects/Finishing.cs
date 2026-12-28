using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Finishing : ProceduralField {
    public sealed record Debanding(PixelPass Picture, float Radius, float Threshold, float Dither) : Finishing;
    public sealed record Antialiasing(PixelPass Picture, Option<PixelPass> Protection, Vector3 Luminance, bool Encoded, float Threshold, int Search) : Finishing;
    public sealed record EncodeGain(PixelPass Standard, PixelPass Alternate, GainMap Map, Gamut Gamut) : Finishing;
    public sealed record DecodeGain(PixelPass Standard, PixelPass Gain, GainMap Map, float Weight) : Finishing;
}

public sealed record Deband(
    [property: Range(0f, 1f)] float Threshold = 2f / byte.MaxValue,
    [property: Range(0f, 4f)] float Dither = 1f) : IEffect<Deband>, IDomains<Deband> {
    public static Deband Default { get; } = new();

    public static Seq<DomainRule<Deband>> Domains { get; } = [
        DomainRule.Of(static (Deband state) => state.Threshold, static _ => Scale.Percent with { Usual = Some((0d, 0.04d)) }),
        DomainRule.Of(static (Deband state) => state.Dither, static _ => Scale.Percent.Within(0d, 4d)),
    ];

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));

    bool IEffect<Deband>.Idle => (float)Radius is 0f && Dither is 0f;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from valid in Fault.Unless(Threshold is >= 0f and <= 1f && Dither is >= 0f and <= 4f, ImagingReason.Range, (Threshold, Dither))
           let radius = (float)double.Min(Radius.Pixels(context.Extent), int.Max(context.Extent.Width, context.Extent.Height))
           select Some(context.Picture(new Finishing.Debanding(input, radius, Threshold, Dither)));
}

public sealed record EdgeAntialias(
    [property: Range(0f, 1f)] float Threshold = 0.06f,
    [property: Range(1, byte.MaxValue)] int Search = 12) : IEffect<EdgeAntialias>, IDomains<EdgeAntialias> {
    public static EdgeAntialias Default { get; } = new();

    public static Seq<DomainRule<EdgeAntialias>> Domains { get; } = [DomainRule.Of(static (EdgeAntialias state) => state.Threshold, static _ => Scale.Percent)];

    [Description("What antialiasing leaves alone")]
    public Option<Coverage> Protection { get; init; }

    bool IEffect<EdgeAntialias>.Idle => Protection == Some(Coverage.Whole);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from valid in Fault.Unless(Threshold is >= 0f and <= 1f && Search is >= 1 and <= byte.MaxValue, ImagingReason.Range, (Threshold, Search))
           from protection in Protection.Traverse(coverage => coverage.Plane(input, context)).As()
           select Some(context.Picture(new Finishing.Antialiasing(input, protection.Flatten(), context.Working.Luminance, context.Signal is not Transfer.Linear, Threshold, Search)));
}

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

    public Fin<PixelPass> Encode(PixelPass standard, PixelPass alternate, Gamut gamut, PixelExtent extent)
        => Valid.Map(PixelPass (_) => new PixelPass.Generated(extent, new Finishing.EncodeGain(standard, alternate, this, gamut)));

    public Fin<PixelPass> Decode(PixelPass standard, PixelPass gain, float displayHeadroom, PixelExtent extent)
        => from valid in Valid
           from headroom in Fault.Unless(displayHeadroom is >= 1f and < float.PositiveInfinity, ImagingReason.Range, displayHeadroom)
           let low = double.Log2(StandardHeadroom)
           let weight = (float)double.Clamp((double.Log2(displayHeadroom) - low) / (double.Log2(AlternateHeadroom) - low), 0d, 1d)
           select weight is 0f ? standard : new PixelPass.Generated(extent, new Finishing.DecodeGain(standard, gain, this, weight));

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Map.Traverse(path =>
            from map in context.Image(path)
            let headroom = DisplayHeadroom.IfNone(() => (float)(context.Display.Peak.Nits.ToDouble() / DisplayDevice.Srgb.Peak.Nits.ToDouble()))
            let light = context.Decoded(input)
            from adjusted in Decode(light, PixelPass.Of(map), headroom, context.Extent)
            select ReferenceEquals(light, adjusted) ? Option<EffectResult>.None
                : Some<EffectResult>(context.Encoded(adjusted)))
            .As().Map(static result => result.Flatten());
}

public sealed record LightLeak([property: Description("Light against the one the leak states")][property: Range(0d, double.PositiveInfinity)] float Strength = 1f) : IEffect<LightLeak>, IDomains<LightLeak> {
    public static LightLeak Default { get; } = new();
    public static LightLeak EdgeFog { get; } = new() { Leak = FilmLeak.EdgeFog };
    public static LightLeak RollEnd { get; } = new() { Leak = FilmLeak.RollEnd };

    public static Seq<DomainRule<LightLeak>> Domains { get; } = [
        DomainRule.Of(static (LightLeak state) => state.Strength, static _ => Scale.Percent.Within(0d, 100d) with { Usual = Some((0d, 4d)) }),
    ];

    [Description("Where the light gets in and how it spreads")] public FilmLeak Leak { get; init; } = FilmLeak.CameraBack;
    [Description("Film the light falls on, which sets the scale of the leak")] public FilmFrame Frame { get; init; } = FilmFrame.Cinema35;
    public Unicolour Color { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);
    public EffectClock Clock { get; init; } = EffectClock.Default;
    [Range(0f, 1f)] public Option<float> Progress { get; init; }

    public EffectNeeds Needs => Strength > 0f && Leak.Openings > 0 ? Clock.Needs : EffectNeeds.None;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        (PixelExtent extent, Point origin) = context.Window.IfNone((context.Extent, default));
        float light = Strength * Progress.Map(static at => at is > 0f and < 1f ? float.SinPi(at) : 0f).IfNone(1f);
        return from valid in Fault.Unless(light is >= 0f and < float.PositiveInfinity && Progress.ForAll(static at => at is >= 0f and <= 1f), ImagingReason.Range, (Strength, Progress))
               from frame in Frame.At(Clock.At(context).Held).Admitted()
               from leak in Leak.Admitted()
               select light is 0f || leak.Openings is 0
                   ? Option<EffectResult>.None
                   : Some<EffectResult>(context.Encoded(new PixelPass.Filtered(context.Decoded(input), new ImageFilter.LightLeak(
                       [leak with { Exposure = light * leak.Exposure, Color = leak.Color * context.Working.Linear(Color).AsVector3() }], frame, extent) { Origin = origin })));
    }
}

[SmartEnum]
public sealed partial class EngravingRelief {
    public static readonly EngravingRelief Height = new();
    public static readonly EngravingRelief Normal = new();
}

public sealed record LineEngraving : IEffect<LineEngraving>, IDomains<LineEngraving> {
    public static LineEngraving Default { get; } = new();

    public static Seq<DomainRule<LineEngraving>> Domains { get; } = [
        DomainRule.Of(static (LineEngraving state) => state.Map, static _ => EffectFiles.Picture),
    ];

    public ShortSideLength Spacing { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(6d));
    public Hatch_layer First { get; init; } = MediaTypes.hatch_layer_engraved;
    public Hatch_layer Crossing { get; init; } = MediaTypes.hatch_layer_engraved_crossing;
    public Unicolour Ink { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Unicolour Paper { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);

    [Description("Share in which lines turn along the form of the picture")]
    [Range(0f, 1f)] public float Following { get; init; }

    [Description("Share in which lines swell until they lay as much ink as the picture is dark")]
    [Range(0f, 1f)] public float Toning { get; init; }

    public float Bend { get; init; } = 1f;
    public Option<string> Map { get; init; }
    public EngravingRelief Relief { get; init; } = EngravingRelief.Height;

    public EffectNeeds Needs => new() { Images = Map.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        ColorEncoding light = new(context.Working, new Transfer.Linear());
        return from valid in Fault.Unless((float)Spacing > 0f && float.IsFinite(Bend), ImagingReason.Range, (Spacing, Bend))
               from map in Map.Traverse(context.Image).As()
               let spacing = float.Max(1f, (float)Spacing.Pixels(context.Extent))
               let drawn = new PixelPass.Filtered(input.Converted(context.Encoding, light), new ImageFilter.Hatched(
                   [First with { spacing = spacing }, Crossing with { spacing = spacing }], context.Working.Linear(Ink), context.Working.Linear(Paper), context.Working) {
                   Hand = Angle.Zero, Following = Following, Toning = Toning,
                   Relief = map.Map(frame => (Relief.Map(height: Hatch_relief.height, normal: Hatch_relief.normal), PixelPass.Of(frame), Bend)),
               })
               select Some<EffectResult>(drawn.Converted(light, context.Encoding));
    }
}
