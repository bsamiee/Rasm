using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class LensFilter {
    public static readonly LensFilter Clear = new("clear", shortest: 0f, longest: 660f);
    public static readonly LensFilter Yellow = new("yellow", shortest: 495f, longest: 660f);
    public static readonly LensFilter Orange = new("orange", shortest: 555f, longest: 660f);
    public static readonly LensFilter Red = new("red", shortest: 600f, longest: 660f);
    public static readonly LensFilter Green = new("green", shortest: 500f, longest: 565f);
    public static readonly LensFilter Blue = new("blue", shortest: 0f, longest: 475f);

    [Description("Wavelengths in nanometers where the filter and a panchromatic film pass half the light")]
    public float Shortest { get; }
    public float Longest { get; }

    internal Fin<Vector3> Response(Gamut working)
        => from rows in StandardObserver.Matching(working)
           let normal = rows.Fold(new Matrix4x4 { M44 = 1f }, static (sum, row) => sum + new Matrix4x4(
               row.Matching.X * row.Matching.X, row.Matching.X * row.Matching.Y, row.Matching.X * row.Matching.Z, 0f,
               row.Matching.Y * row.Matching.X, row.Matching.Y * row.Matching.Y, row.Matching.Y * row.Matching.Z, 0f,
               row.Matching.Z * row.Matching.X, row.Matching.Z * row.Matching.Y, row.Matching.Z * row.Matching.Z, 0f, 0f, 0f, 0f, 0f))
           let seen = rows.Fold(Vector3.Zero, (sum, row) => sum + row.Matching * Passed(row.Wavelength))
           from inverse in ColorTransform.Affine.Inverted(normal)
           let weights = Vector3.Transform(seen, inverse)
           from exposed in Fault.Unless(Vector3.Sum(weights) > 0f, ImagingReason.Degenerate, this)
           select weights / Vector3.Sum(weights);

    private float Passed(float wavelength) {
        const float Slope = 8f;
        return 1f / ((1f + float.Exp((Shortest - wavelength) / Slope)) * (1f + float.Exp((wavelength - Longest) / Slope)));
    }
}

public sealed record Monochrome(LensFilter Filter, [property: Range(0f, 1f)] float Amount = 1f) : IEffect<Monochrome>, IDomains<Monochrome> {
    public static Monochrome Default { get; } = new(LensFilter.Clear);
    public static Seq<EffectLook<Monochrome>> Looks { get; } = [.. LensFilter.Items.Select(static filter => new EffectLook<Monochrome>(filter.Key, new Monochrome(filter)))];
    public static Seq<DomainRule<Monochrome>> Domains { get; } = [DomainRule.Of(static (Monochrome state) => state.Amount, static _ => Scale.Percent)];

    [Description("Ink added to or taken from each hue before the conversion")]
    public InkFamilies Inks { get; init; } = InkAdjustment.Default.Inks;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Amount is 0f ? Option<EffectResult>.None
            : Filter.Response(context.Working).Map(response => EffectResult.Graded(input, new ColorTransform.SelectiveColor(Inks, response, Amount, context.Working)));
}
