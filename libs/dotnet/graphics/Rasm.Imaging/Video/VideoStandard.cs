using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Wacton.Unicolour;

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
        => Transmitted(input, context, light => VideoSignal.Decomposed(light, Ybr, Encoding(context), planes));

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
