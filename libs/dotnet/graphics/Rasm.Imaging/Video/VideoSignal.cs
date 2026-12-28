using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Media;
using Wacton.Unicolour;
using static Rasm.Imaging.Media.MediaTypes;

namespace Rasm.Imaging.Video;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class VideoStandard {
    public static readonly VideoStandard Rec601 = new("rec601", YbrConfiguration.Rec601);
    public static readonly VideoStandard Rec709 = new("rec709", YbrConfiguration.Rec709);

    public YbrConfiguration Ybr { get; }

    public Vector3 Luminance => new((float)Ybr.Kr, (float)Ybr.Kg, (float)Ybr.Kb);

    public static Transfer Encoding(EffectContext context) => context.DisplayReferred ? new Transfer.Linear() : context.Display.Encoding.Transfer;

    public Fin<Picture> Decomposed(Picture input, EffectContext context, Func<Picture, Fin<Picture>> planes)
        => Transmitted(input, context, light => {
            Configuration signal = new(ybrConfig: Ybr);
            ColorTransform forward = ColorTransform.Of([Encoding(context).Encode, new ColorTransform.Affine(Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr))]);
            return from back in forward.Inverse()
                   from processed in planes(new Picture.Point(light.Straight, forward))
                   select light.Recolored(new Picture.Point(processed.Opaque, back));
        });

    internal static Fin<Picture> Transmitted(Picture input, EffectContext context, Func<Picture, Fin<Picture>> codec)
        => context.DisplayReferred ? codec(input) : codec(context.Decoded(input)).Map(coded => context.Encoded(coded));
}

[ValueObject<int>(
    ConversionToKeyMemberType = ConversionOperatorsGeneration.None, UnsafeConversionToKeyMemberType = ConversionOperatorsGeneration.Implicit, SkipIParsable = true,
    AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None,
    MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<ImagingReason>>]
public sealed partial class ScanLines {
    static partial void ValidateFactoryArguments(ref Fault<ImagingReason>? validationError, ref int value) => validationError = value >= 1 ? null : Fault.Of(ImagingReason.Range, value);
}

public sealed record AnalogVideo(
    [property: Description("Camera, wires, tapes and set the picture passes, with what bends the signal between them")] Video_path Path) : IEffect<AnalogVideo> {
    public static AnalogVideo Default { get; } = new(video_path_vhs);

    public static Seq<EffectLook<AnalogVideo>> Looks { get; } = MediaRecords.Looks(typeof(MediaTypes), static (Video_path path) => new AnalogVideo(path));

    public EffectClock Clock { get; init; } = EffectClock.Default;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Some<EffectResult>(input.Recolored(context.Encoded(new Picture.Generated(context.Extent, new PlayedVideo(context.Decoded(input), Path) { Time = Clock.At(context).Held }))));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MediaRecords {
    internal static Seq<EffectLook<TEffect>> Looks<TEffect, TRecord>(Type presets, Func<TRecord, TEffect> opened) where TEffect : class, IEffect<TEffect> where TRecord : unmanaged
        => toSeq(presets.GetFields(BindingFlags.Public | BindingFlags.Static))
            .Choose(static field => field.GetValue(null) is TRecord preset ? Some((Key: field.Name.Split('_', 3)[^1], Preset: preset)) : None)
            .Map(row => new EffectLook<TEffect>(row.Key, opened(row.Preset)) { Caption = CultureInfo.InvariantCulture.TextInfo.ToTitleCase(row.Key.Replace('_', ' ')) })
            .Filter(static look => !look.State.Equals(TEffect.Default))
            .Strict();
}
