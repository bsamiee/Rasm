using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Grade;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Media;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SceneExposure([property: Range(-SceneExposure.Reach, SceneExposure.Reach)] float Stops = 0f) : IEffect<SceneExposure>, IDomains<SceneExposure> {
    public static Seq<DomainRule<SceneExposure>> Domains { get; } = [
        DomainRule.Of(static (SceneExposure state) => state.Stops, static _ => Scale.Free.Within(-Reach, Reach) with { Usual = Some((-4d, 4d)) }),
    ];

    private const float Reach = 10f;

    public static SceneExposure Default { get; } = new();

    public static Fin<SceneExposure> Metered(Vector3 light, Gamut working)
        => float.Log2(Metering.MiddleGray / Vector3.Dot(working.Luminance, light)) switch {
            >= -Reach and <= Reach and var stops => new SceneExposure(stops),
            _ => Fault.Of(ImagingReason.Range, light),
        };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) => Stops is 0f ? None : Some<EffectResult>(input.Exposed(Stops));

    public EffectContext After(float mix, EffectContext context) => context with { Exposure = context.Exposure + double.Log2(double.Lerp(1d, double.Exp2(Stops), mix)) };
}

public sealed record WhiteBalance(Wacton.Unicolour.Temperature White) : IEffect<WhiteBalance>, IDomains<WhiteBalance> {
    public static WhiteBalance Default { get; } = new(Configuration.Default.Xyz.WhitePoint.Temperature);

    public static Seq<DomainRule<WhiteBalance>> Domains { get; } = [
        DomainRule.Of(
            static (WhiteBalance state) => state.White.Cct,
            static _ => new Scale(new Notation.Physical(UnitsNet.Units.TemperatureUnit.Kelvin)) { Curve = new ScaleCurve.Log(), Usual = Some((2500d, 10500d)) }.Within(1d, 40000d)),
        DomainRule.Of(static (WhiteBalance state) => state.White.Duv, static _ => Scale.Free.Within(-0.05d, 0.05d) with { Step = 0.0001d }),
    ];

    public static Seq<EffectLook<WhiteBalance>> Looks { get; } =
        StandardObserver.Illuminants.Map(static illuminant => new EffectLook<WhiteBalance>(illuminant.Name, Of(illuminant)));

    public static WhiteBalance Of(Illuminant illuminant) => new(illuminant.GetWhitePoint(Observer.Degree2).Temperature);

    public static Fin<WhiteBalance> Neutral(Vector3 light, Gamut working) => working.Temperature(light).Map(static white => new WhiteBalance(white));

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this == Default ? None : EffectResult.Graded(input, new ColorTransform.Affine(context.Working.Adapting(White.WhitePoint)));
}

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
                row, static _ => Scale.Free.Within(-2d, 2d), static channel => channel.X, static channel => channel.Y, static channel => channel.Z));

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        Vector3 weights = context.Working.Luminance;
        Vector3 correction = PreserveLuminance ? weights - (Red * weights.X + Green * weights.Y + Blue * weights.Z) : Vector3.Zero;
        Vector3 offset = PreserveLuminance ? Offset - new Vector3(Vector3.Dot(weights, Offset)) : Offset;
        return this == Default ? None : EffectResult.Graded(input, new ColorTransform.Affine(
            Gamut.Columns(rgb => new Vector3(Vector3.Dot(Red, rgb), Vector3.Dot(Green, rgb), Vector3.Dot(Blue, rgb)) + new Vector3(Vector3.Dot(correction, rgb)))
            * Matrix4x4.CreateTranslation(offset)));
    }
}

public sealed record ColorWheels(GradingWheels Wheels) : IEffect<ColorWheels>, IDomains<ColorWheels> {
    public static ColorWheels Default { get; } = new(new GradingWheels(GradingRgbm.Unit, GradingRgbm.Unit, GradingRgbm.Unit, GradingRgbm.Unit, 0.333f, 0.55f, 0.45f));

    public static Seq<DomainRule<ColorWheels>> Domains { get; } = [
        .. Seq<Expression<Func<ColorWheels, GradingRgbm>>>(
                static state => state.Wheels.Global, static state => state.Wheels.Shadows, static state => state.Wheels.Midtones, static state => state.Wheels.Highlights)
            .Bind(static wheel => DomainRule.Each(
                wheel, static _ => Scale.Free.Within(0d, 4d) with { Usual = Some((0.5d, 1.5d)) },
                static channel => channel.Red, static channel => channel.Green, static channel => channel.Blue, static channel => channel.Master)),
        .. Seq<Expression<Func<ColorWheels, float>>>(
                static state => state.Wheels.ShadowsEnd, static state => state.Wheels.HighlightsStart, static state => state.Wheels.HighlightsWidth)
            .Map(static zone => DomainRule.Of(zone, static _ => Scale.Percent)),
        .. DomainRule.Each(static (ColorWheels state) => state.Wheels, static _ => Scale.Free.Within(0d, 4d) with { Usual = Some((0d, 2d)) },
            static wheels => wheels.ShadowSaturation, static wheels => wheels.MidtoneSaturation, static wheels => wheels.HighlightSaturation),
    ];

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) => EffectResult.Graded(input, Wheels.Graded(context.Working));
}

public sealed record ColorDecisionList(ColorTransform.Cdl Correction, LutInput Input) : IEffect<ColorDecisionList>, IDomains<ColorDecisionList> {
    public static ColorDecisionList Default { get; } = new(
        new ColorTransform.Cdl(CdlStyle.FwdNoClamp,
        Vector3.One, Vector3.Zero, Vector3.One, 1f), new LutInput.Log(GradingLog.AgXAllocation));

    public static Seq<DomainRule<ColorDecisionList>> Domains { get; } = [
        .. Seq<(Expression<Func<ColorDecisionList, Vector3>> Member, Scale Limit)>(
                (state => state.Correction.Slope, Scale.Free.Within(0d, 4d)),
                (state => state.Correction.Offset, Scale.Free.Within(-1d, 1d)),
                (state => state.Correction.Power, Scale.Free.Within(0.1d, 4d)))
            .Bind(static row => DomainRule.Each(row.Member, _ => row.Limit, channel => channel.X, channel => channel.Y, channel => channel.Z)),
        DomainRule.Of(static (ColorDecisionList state) => state.Correction.Saturation, static _ => Scale.Free.Within(0d, 4d) with { Usual = Some((0d, 2d)) }),
    ];

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Correction == Default.Correction ? Option<EffectResult>.None
            : Input.Space.Map(space => EffectResult.Graded(input, space.Around(context.Encoding, Correction)));
}

public sealed record ContrastGrade(
    [property: Range(0.01f, 4f)] float Amount = 1f,
    [property: Description("Stops from middle gray where contrast turns")][property: Range(-7f, 7f)] float Pivot = 0f,
    [property: Range(-1f, 1f)] float Vibrance = 0f,
    [property: Range(0f, 4f)] float Saturation = 1f) : IEffect<ContrastGrade>, IDomains<ContrastGrade> {
    public static Seq<DomainRule<ContrastGrade>> Domains { get; } = [
        DomainRule.Of(static (ContrastGrade state) => state.Amount, static _ => Scale.Free.Within(0.01d, 4d) with { Usual = Some((0.5d, 2d)) }),
    ];

    public static ContrastGrade Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => EffectResult.Graded(input, (GradingPrimary.Neutral(GradingStyle.Linear) with {
            Contrast = GradingRgbm.Unit with { Master = Amount },
            Pivot = Pivot,
            Vibrance = Vibrance,
            Saturation = Saturation,
        }).Graded(GradingStyle.Linear, context.Working));
}

public sealed record Levels(
    [property: Description("Scene light that becomes black")][property: Range(-1f, 1f)] float Black = 0f,
    [property: Description("Stops from black to scene light that becomes white")][property: Range(-8f, 8f)] float White = 0f) : IEffect<Levels>, IDomains<Levels> {
    public static Seq<DomainRule<Levels>> Domains { get; } = [
        DomainRule.Of(static (Levels state) => state.Black, static _ => Scale.Free.Within(-1d, 1d) with { Usual = Some((-0.2d, 0.2d)) }),
    ];

    public static Levels Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => this == Default ? Option<EffectResult>.None
            : from gain in Fault.Unless(float.IsFinite(Black), ImagingReason.Range, Black).Map(_ => float.Exp2(-White))
              let offset = -Black * gain
              from finite in Fault.Unless(float.IsNormal(gain) && float.IsFinite(offset), ImagingReason.Range, White)
              select EffectResult.Graded(input,
                  new ColorTransform.Affine(Matrix4x4.CreateScale(gain) * Matrix4x4.CreateTranslation(new Vector3(offset))));
}

public sealed record ToneZones(GradingTone Zones) : IEffect<ToneZones>, IDomains<ToneZones> {
    public static ToneZones Default { get; } = new(GradingTone.Neutral(GradingStyle.Linear));

    public static Seq<DomainRule<ToneZones>> Domains { get; } = [
        .. Seq<Expression<Func<ToneZones, GradingRgbmsw>>>(
                static state => state.Zones.Blacks, static state => state.Zones.Shadows, static state => state.Zones.Midtones,
                static state => state.Zones.Highlights, static state => state.Zones.Whites)
            .Bind(static zone =>
                DomainRule.Each(zone, static _ => Scale.Free.Within(0.01d, 1.99d),
                    static channel => channel.Red, static channel => channel.Green, static channel => channel.Blue, static channel => channel.Master)
                + DomainRule.Each(zone, static _ => Scale.Free.Within(-10d, 10d), static channel => channel.Start, static channel => channel.Width)),
        DomainRule.Of(static (ToneZones state) => state.Zones.SContrast, static _ => Scale.Free.Within(0.01d, 1.99d) with { Usual = Some((0.5d, 1.5d)) }),
    ];

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) => EffectResult.Graded(input, Zones.Graded(GradingStyle.Linear));
}

public sealed record HueCurveGrade(GradingHueCurve Curves) : IEffect<HueCurveGrade> {
    public static HueCurveGrade Default { get; } = new(GradingHueCurve.Neutral(GradingStyle.Linear));

    public Fin<HueCurveGrade> Pinned(HueCurveKind curve, HueRange around)
        => from pins in Seq(-0.5f, 0f, 0.5f).Traverse(side => Fraction.Validated(Euclid.Modulus(around.Center.X + side * around.Width.X, 1f))).As()
           let tone = Curves.Curves[curve]
           from knots in ToneCurve.Validated(toSeq((tone.Knots + pins.Map(at => new UnitPoint(at, tone.At(at)))).DistinctBy(static knot => knot.X).OrderBy(static knot => knot.X)))
           select this with { Curves = Curves.Reshaped(curve, knots) };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) => EffectResult.Graded(input, Curves.Graded(GradingStyle.Linear, context.Working));
}

public sealed record PointCurveGrade(GradingRgbCurve Curves, [property: Range(0f, 1f)] float PreserveHue = 0f) : IEffect<PointCurveGrade> {
    public static PointCurveGrade Default { get; } = new(GradingRgbCurve.Neutral(GradingStyle.Linear));

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) => EffectResult.Graded(input, Curves.Graded(GradingStyle.Linear, PreserveHue));
}

public sealed record SelectiveColor(
    HueRange Range,
    UnitsNet.Angle Shift = default,
    [property: Range(0f, 4f)] float Saturation = 1f,
    [property: Description("Stops of light inside the range")][property: Range(-4f, 4f)] float Exposure = 0f) : IEffect<SelectiveColor>, IDomains<SelectiveColor> {
    public static SelectiveColor Default { get; } = new(HueRange.Open);

    public static Seq<DomainRule<SelectiveColor>> Domains { get; } =
        [DomainRule.Of(static (SelectiveColor state) => state.Saturation, static _ => Scale.Free.Within(0d, 4d) with { Usual = Some((0d, 2d)) }),
         DomainRule.Of(static (SelectiveColor state) => state.Shift, static _ => Scale.Angle.Within(-double.Pi, double.Pi) with { Curve = new ScaleCurve.Periodic(double.Tau) })];

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => EffectResult.Graded(input, Range.Graded(GradingStyle.Linear, context.Working, (float)Shift.Revolutions, Saturation, Exposure));
}

public sealed record InkAdjustment(InkFamilies Inks, [property: Range(0f, 1f)] float Amount = 1f) : IEffect<InkAdjustment>, IDomains<InkAdjustment> {
    public static InkAdjustment Default { get; } = new(new InkFamilies(toSeq(Range(0, 6)).Map(static family => (family / 6f, default(InkChange)))));

    public static Seq<DomainRule<InkAdjustment>> Domains { get; } = [DomainRule.Of(static (InkAdjustment state) => state.Amount, static _ => Scale.Percent)];

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) {
        InkChange Shared(InkChange change) => new(Amount * change.Ink, Amount * change.Black);
        InkFamilies inks = Inks with {
            Hues = Inks.Hues.Map(hue => (hue.Center, Shared(hue.Change))),
            Whites = Shared(Inks.Whites),
            Neutrals = Shared(Inks.Neutrals),
            Blacks = Shared(Inks.Blacks),
        };
        return inks.Hues.Map(static hue => hue.Change).Append([inks.Whites, inks.Neutrals, inks.Blacks]).ForAll(static change => change == default) ? Option<EffectResult>.None
            : EffectResult.Graded(input, new ColorTransform.SelectiveColor(inks, Vector3.Zero, 0f, context.Working));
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

public sealed record Monochrome(LensFilter Filter, [property: Range(0f, 1f)] float Amount = 1f) : IEffect<Monochrome>, IDomains<Monochrome> {
    public static Monochrome Default { get; } = new(LensFilter.Clear);
    public static Seq<EffectLook<Monochrome>> Looks { get; } = [.. LensFilter.Items.Select(static filter => new EffectLook<Monochrome>(filter.Key, new Monochrome(filter)))];
    public static Seq<DomainRule<Monochrome>> Domains { get; } = [DomainRule.Of(static (Monochrome state) => state.Amount, static _ => Scale.Percent)];

    [Description("Ink added to or taken from each hue before the conversion")]
    public InkFamilies Inks { get; init; } = InkAdjustment.Default.Inks;

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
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

public sealed record ColorVision(ConeKind Cone, [property: Description("Share of the cone's response lost")][property: Range(0f, 1f)] float Severity = 1f)
    : IEffect<ColorVision>, IDomains<ColorVision> {
    public static ColorVision Default { get; } = new(ConeKind.Medium);

    public static Seq<EffectLook<ColorVision>> Looks { get; } = [
        new("Protanopia", new ColorVision(ConeKind.Long)), new("Deuteranopia", Default), new("Tritanopia", new ColorVision(ConeKind.Short)),
        new("Deuteranomaly Corrected", new ColorVision(ConeKind.Medium, 0.6f) { Corrected = true }),
    ];

    public static Seq<DomainRule<ColorVision>> Domains { get; } = [DomainRule.Of(static (ColorVision state) => state.Severity, static _ => Scale.Percent)];

    [Description("Moves the lost difference into colors the eye still tells apart, in place of showing the loss")]
    public bool Corrected { get; init; }

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Severity is 0f ? Option<EffectResult>.None : Cone.Missing(context.Working, Severity).Map(seen => EffectResult.Graded(input, new ColorTransform.Affine(
            Corrected ? Gamut.Columns(rgb => rgb + Moved(rgb - Vector3.Transform(rgb, seen))) : seen)));

    private Vector3 Moved(Vector3 lost) => (lost + new Vector3(0.7f * Vector3.Dot(lost, Cone.Axis))) * (Vector3.One - Cone.Axis);
}

public sealed record HueIsolation(HueRange Range) : IEffect<HueIsolation> {
    public static HueIsolation Default { get; } = new(HueRange.Open);

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context) => EffectResult.Graded(input, Range.Isolated(GradingStyle.Linear, context.Working));
}

public sealed record GradientMapping(ColorRamp Ramp) : IEffect<GradientMapping> {
    public static GradientMapping Default { get; } = new(Ramps.Grayscale);

    public static EffectLook<GradientMapping> Thermal { get; } =
        new(nameof(Thermal), new GradientMapping(new ColorRamp.Smooth(Seq(
            new Unicolour(ColourSpace.Rgb, 0.05d, 0.08d, 0.35d), new Unicolour(ColourSpace.Rgb, 0.1d, 0.55d, 0.78d),
            new Unicolour(ColourSpace.Rgb, 0.95d, 0.62d, 0.12d), new Unicolour(ColourSpace.Rgb, 1d, 0.96d, 0.85d))
            .Zip(Fraction.Partition(4), static (color, at) => new Stop(new ColorValue.Fixed(color), at)))));

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => context.Ramp(Ramp).Map(table => EffectResult.Graded(input, ColorTransform.Of([
            context.Signal.Decode, new ColorTransform.Ramp(table, context.Working, ColorTransform.Of([])), context.Signal.Encode])));
}

public sealed record ReferenceGamutCompression(Option<Gamut> Target, GamutCompression Compression, bool ShowOutOfGamut = false)
    : IEffect<ReferenceGamutCompression>, IDomains<ReferenceGamutCompression> {
    public static ReferenceGamutCompression Default { get; } = new(None, GamutCompression.Reference);

    public static Seq<DomainRule<ReferenceGamutCompression>> Domains { get; } =
        [DomainRule.Of(static (ReferenceGamutCompression state) => state.Target, static _ => Gamut.Known)];

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => EffectResult.Graded(input, LutSpace.Of(new ColorEncoding(Target.IfNone(context.Working), new Transfer.Linear())).Around(
            context.Encoding, ShowOutOfGamut ? new ColorTransform.GamutCheck() : new ColorTransform.GamutCompression(Compression)));
}

public sealed record ColorLut(Option<string> Lut, LutInput Input) : IEffect<ColorLut>, IDomains<ColorLut> {
    public static ColorLut Default { get; } = new(None, LutInput.Encoded.Default);

    public static Seq<DomainRule<ColorLut>> Domains { get; } =
        [DomainRule.Of(
            (ColorLut state) => state.Lut,
            static _ => new FileRules(FileChoice.Open) { Kinds = [("Color table", toSeq(LutFormat.Items).Map(static format => format.Extension))] })];

    [Description("Share of the picture's own light and dark kept under the look")]
    [Range(0f, 1f)] public float KeptTone { get; init; }
    [Description("Share of the picture's own color kept under the look")]
    [Range(0f, 1f)] public float KeptColor { get; init; }
    [Description("Carry light brighter than the table past its last entry")]
    public bool Extended { get; init; }

    public EffectNeeds Needs => new() { Luts = Lut.ToSeq() };

    private ColorTransform Kept(ColorTransform table) => ColorTransform.Of(table.Steps.Map(step => step is ColorTransform.Cube cube
        ? cube with { KeptTone = KeptTone, KeptColor = KeptColor, Extended = Extended } : step));

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Lut.Traverse(path => (context.Lut(path), Input.Space).Apply(EffectResult (table, space) => new PixelPass.Point(input, space.Around(context.Encoding, Kept(table)))).As()).As();
}

public closed record LutInput {
    public sealed record Encoded(Gamut Gamut, Transfer Transfer) : LutInput, IDomains<Encoded> {
        public static Encoded Default { get; } = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

        public static Seq<DomainRule<Encoded>> Domains { get; } = [
            DomainRule.Of(static (Encoded state) => state.Gamut, static _ => Gamut.Known),
            DomainRule.Of(static (Encoded state) => state.Transfer, static _ => Transfer.Known),
        ];
    }

    public sealed record Log(GradingLog Grading) : LutInput {
        public static Log Default { get; } = new(GradingLog.AgXLog);
    }

    public Fin<LutSpace> Space
        => this switch {
            Encoded { Gamut: var gamut, Transfer: var transfer } => LutSpace.Of(new ColorEncoding(gamut, transfer)),
            Log { Grading: var grading } => grading.Space,
        };
}

[SmartEnum<string>]
public sealed partial class GradingLog {
    public static readonly GradingLog AgXAllocation = new("agx-allocation", LutSpace.AgXLog);
    public static readonly GradingLog AgXLog = new("agx-log", AgXBase.Log);
    public static readonly GradingLog FilmicLog = new("filmic-log", LutSpace.Filmic);

    public Fin<LutSpace> Space { get; }
}
