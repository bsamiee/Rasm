using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ChannelMixer(Vector3 Red, Vector3 Green, Vector3 Blue, Vector3 Offset = default, bool PreserveLuminance = false)
    : IEffect<ChannelMixer>, IDomains<ChannelMixer> {
    public static ChannelMixer Default { get; } = new(Vector3.UnitX, Vector3.UnitY, Vector3.UnitZ);

    public static Fin<ChannelMixer> Balanced(Vector3 darkest, Vector3 brightest, Gamut working)
        => from spread in Fault.Unless(Vector3.GreaterThanAll(brightest, darkest) && Vector3.AllWhereAllBitsSet(Vector3.IsFinite(brightest - darkest)), ImagingReason.Degenerate, (darkest, brightest))
           let ends = (Low: Vector3.Dot(working.Luminance, darkest), High: Vector3.Dot(working.Luminance, brightest))
           let gain = new Vector3(ends.High - ends.Low) / (brightest - darkest)
           select new ChannelMixer(gain.X * Vector3.UnitX, gain.Y * Vector3.UnitY, gain.Z * Vector3.UnitZ, new Vector3(ends.Low) - gain * darkest);

    public static Seq<DomainRule<ChannelMixer>> Domains { get; } =
        Seq<Expression<Func<ChannelMixer, Vector3>>>(static state => state.Red, static state => state.Green, static state => state.Blue, static state => state.Offset)
            .Bind(static row => DomainRule.Each(
                row, static _ => Scale.Free.Within(-8d, 8d) with { Usual = Some((-2d, 2d)) }, static channel => channel.X, static channel => channel.Y, static channel => channel.Z));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        Vector3 weights = context.Working.Luminance;
        Vector3 correction = PreserveLuminance ? weights - (Red * weights.X + Green * weights.Y + Blue * weights.Z) : Vector3.Zero;
        Vector3 offset = PreserveLuminance ? Offset - new Vector3(Vector3.Dot(weights, Offset)) : Offset;
        return this == Default ? None : EffectResult.Graded(input, new ColorTransform.Affine(
            Gamut.Columns(rgb => new Vector3(Vector3.Dot(Red, rgb), Vector3.Dot(Green, rgb), Vector3.Dot(Blue, rgb)) + new Vector3(Vector3.Dot(correction, rgb)))
            * Matrix4x4.CreateTranslation(offset)));
    }
}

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

public sealed record Monochrome(LensFilter Filter, [property: Unit(RatioUnit.DecimalFraction)] [property: Range(0f, 1f)] float Amount = 1f) : IEffect<Monochrome> {
    public static Monochrome Default { get; } = new(LensFilter.Clear);
    public static Seq<EffectLook<Monochrome>> Looks { get; } = [.. LensFilter.Items.Select(static filter => new EffectLook<Monochrome>(filter.Key, new Monochrome(filter)))];

    [Description("Ink added to or taken from each hue before the conversion")]
    public InkFamilies Inks { get; init; } = InkAdjustment.Default.Inks;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Amount is 0f ? Option<EffectResult>.None
            : Filter.Response(context.Working).Map(response => EffectResult.Graded(input, new ColorTransform.SelectiveColor(Inks, response, Amount, context.Working)));
}

[SmartEnum<string>]
public sealed partial class ConeKind {
    public static readonly ConeKind Long = new("long", axis: Vector3.UnitX, anchor: Vector3.UnitZ);
    public static readonly ConeKind Medium = new("medium", axis: Vector3.UnitY, anchor: Vector3.UnitZ);
    public static readonly ConeKind Short = new("short", axis: Vector3.UnitZ, anchor: Vector3.UnitX);

    private static readonly Matrix4x4 s_cones = Gamut.Columns(static xyz => new Vector3(
        Vector3.Dot(new(0.210576f, 0.855098f, -0.0396983f), xyz), Vector3.Dot(new(-0.417076f, 1.17726f, 0.0722496f), xyz), 0.516573f * xyz.Z));

    internal Vector3 Axis { get; }
    internal Vector3 Anchor { get; }

    internal Fin<Matrix4x4> Missing(Gamut working, float severity)
        => from response in Fin.Succ(working.ToXyz * s_cones)
           from inverse in ColorTransform.Affine.Inverted(response)
           let normal = Vector3.Cross(Vector3.Transform(Vector3.One, response), Vector3.Transform(Anchor, response))
           from seen in Fault.Unless(Vector3.Dot(normal, Axis) is not 0f, ImagingReason.Degenerate, this)
           select response * Gamut.Columns(cones => cones - severity * (Vector3.Dot(normal, cones) / Vector3.Dot(normal, Axis)) * Axis) * inverse;
}

public sealed record ColorVision(ConeKind Cone, [property: Description("Share of the cone's response lost")][property: Unit(RatioUnit.DecimalFraction)] [property: Range(0f, 1f)] float Severity = 1f)
    : IEffect<ColorVision> {
    public static ColorVision Default { get; } = new(ConeKind.Medium);

    public static Seq<EffectLook<ColorVision>> Looks { get; } = [
        new("Protanopia", new ColorVision(ConeKind.Long)), new("Deuteranopia", Default), new("Tritanopia", new ColorVision(ConeKind.Short)),
        new("Deuteranomaly Corrected", new ColorVision(ConeKind.Medium, 0.6f) { Corrected = true }),
    ];

    [Description("Moves the lost difference into colors the eye still tells apart, in place of showing the loss")]
    public bool Corrected { get; init; }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Severity is 0f ? Option<EffectResult>.None : Cone.Missing(context.Working, Severity).Map(seen => EffectResult.Graded(input, new ColorTransform.Affine(
            Corrected ? Gamut.Columns(rgb => rgb + Moved(rgb - Vector3.Transform(rgb, seen))) : seen)));

    private Vector3 Moved(Vector3 lost) => (lost + new Vector3(0.7f * Vector3.Dot(lost, Cone.Axis))) * (Vector3.One - Cone.Axis);
}

public sealed record GradientMapping(ColorRamp Ramp) : IEffect<GradientMapping> {
    public static GradientMapping Default { get; } = new(Ramps.Grayscale);

    public static EffectLook<GradientMapping> Thermal { get; } =
        new(nameof(Thermal), new GradientMapping(new ColorRamp.Smooth(Seq(
            new Unicolour(ColourSpace.Rgb, 0.05d, 0.08d, 0.35d), new Unicolour(ColourSpace.Rgb, 0.1d, 0.55d, 0.78d),
            new Unicolour(ColourSpace.Rgb, 0.95d, 0.62d, 0.12d), new Unicolour(ColourSpace.Rgb, 1d, 0.96d, 0.85d))
            .Zip(Fraction.Partition(4), static (color, at) => new RampStop(color, at)))));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => context.Ramp(Ramp).Map(table => EffectResult.Graded(input, ColorTransform.Of([
            context.Signal.Decode, new ColorTransform.Ramp(table, context.Working, ColorTransform.Of([])), context.Signal.Encode])));
}
