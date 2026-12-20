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
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Media;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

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

    public EffectNeeds Needs => new() { Luts = Lut.ToSeq() };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => Lut.Traverse(path => (context.Lut(path), Input.Space).Apply(EffectResult (table, space) => new PixelPass.Point(input, space.Around(context.Encoding, table))).As()).As();
}

public closed record LutInput {
    public Fin<LutSpace> Space
        => this switch {
            Encoded { Gamut: var gamut, Transfer: var transfer } => LutSpace.Of(new ColorEncoding(gamut, transfer)),
            Log { Grading: var grading } => grading.Space,
        };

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
}

[SmartEnum<string>]
public sealed partial class GradingLog {
    public static readonly GradingLog AgXAllocation = new("agx-allocation", LutSpace.AgXLog);
    public static readonly GradingLog AgXLog = new("agx-log", AgXBase.Log);
    public static readonly GradingLog FilmicLog = new("filmic-log", LutSpace.Filmic);

    public Fin<LutSpace> Space { get; }
}
