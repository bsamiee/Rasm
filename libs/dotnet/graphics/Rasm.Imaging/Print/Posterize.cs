using System.ComponentModel;
using System.Numerics.Tensors;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Posterized : QuantizationScheme {
    public Quantizer Levels { get; }
    public float Amount { get; }
    public float PreserveHue { get; }
    public float Cell { get; }
    public Transfer Encoding { get; init; } = new Transfer.Linear();

    private Posterized(Quantizer levels, float amount, float preserveHue, float cell) => (Levels, Amount, PreserveHue, Cell) = (levels, amount, preserveHue, cell);

    [MethodShape]
    public static Fin<Posterized> Validated(Quantizer levels, float amount, float preserveHue, float cell)
        => Fault.Unless(cell > 0f && TensorPrimitives.IsFiniteAll([cell, amount, preserveHue]), ImagingReason.Range,
            (amount, preserveHue, cell)).Map(_ => new Posterized(levels, amount, preserveHue, cell));
}

public sealed record Posterize(
    [property: Description("Levels each color channel rounds to")] int Levels = 9,
    [property: Description("0 posterizes each channel alone, 1 keeps the hue of each light")] float RetainHue = 0f,
    [property: Description("Ordered dither added before rounding, in steps of one level")] float DitherStrength = 0f) : IEffect<Posterize>, IDomains<Posterize> {
    public static Seq<DomainRule<Posterize>> Domains { get; } = [
        DomainRule.Of(static (Posterize state) => state.Levels, static _ => Scale.Count.Above(2d) with { Usual = Some((2d, 24d)) }),
    ];

    public static Posterize Default { get; } = new();

    [Description("Side of one ordered dither cell, one pixel unless set")]
    public Option<ShortSideLength> DitherCell { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from levels in Quantizer.Validated(Levels)
           from scheme in Posterized.Validated(levels, DitherStrength, RetainHue, DitherCell.Map(cell => (float)cell.Pixels(context.Extent)).IfNone(1f))
           select Some<EffectResult>(new PixelPass.Quantized(input, scheme with { Encoding = context.Signal }));
}
