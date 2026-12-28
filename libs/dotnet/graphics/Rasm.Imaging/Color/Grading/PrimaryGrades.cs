using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GradingRgbm(float Red, float Green, float Blue, float Master) {
    public static GradingRgbm Zero { get; } = new(0f, 0f, 0f, 0f);
    public static GradingRgbm Unit { get; } = new(1f, 1f, 1f, 1f);

    internal Vector3 Sum => new Vector3(Red, Green, Blue) + new Vector3(Master);

    internal Vector3 Product(float lowerBound = float.NegativeInfinity) => Vector3.Max(new(Red, Green, Blue), new(lowerBound)) * float.Max(Master, lowerBound);
}

public sealed record PrimaryCorrection(
    Vector3 Offset, float Anchor, Vector3 Scale, float Black, float White, Vector3 Power, float Saturation, float Vibrance, float ClampBlack, float ClampWhite) {
    [Description("Light added to black, which fades out toward 1")] public Vector3 Lift { get; init; }
    [Description("Share of the hue a power on each channel keeps")] public float PreserveHue { get; init; }

    public bool IsIdentity => Lift == Vector3.Zero && Saturation is 1f && Vibrance is 0f && ClampBlack is float.NegativeInfinity && ClampWhite is float.PositiveInfinity
        && Offset == Vector3.Zero && Scale == Vector3.One && Power == Vector3.One;
}

public sealed record GradingPrimary(
    GradingRgbm Brightness, GradingRgbm Contrast, GradingRgbm Gamma, GradingRgbm Offset, GradingRgbm Exposure, GradingRgbm Lift, GradingRgbm Gain,
    float Saturation, float Vibrance, float Pivot, float PivotBlack, float PivotWhite, float ClampBlack, float ClampWhite) {
    private const float LowerBound = 0.01f;

    public static GradingPrimary Neutral(GradingStyle style)
        => new(
            GradingRgbm.Zero, GradingRgbm.Unit, GradingRgbm.Unit, GradingRgbm.Zero, GradingRgbm.Zero, GradingRgbm.Zero, GradingRgbm.Unit, 1f, 0f,
            style.Map(log: -0.2f, linear: 0f, video: Metering.MiddleGray), 0f, 1f, float.NegativeInfinity, float.PositiveInfinity);

    public Option<ColorTransform> Graded(GradingStyle style, Gamut working) {
        float white = float.Max(PivotWhite, PivotBlack + LowerBound);
        PrimaryCorrection correction = style.Switch(
            (Self: this, White: white),
            log: static state => state.Self.Corrected(
                state.Self.Brightness.Sum * (6.25f / 1023f), 0.5f + state.Self.Pivot * 0.5f, state.Self.Contrast.Product(),
                state.Self.PivotBlack, state.White, Vector3.One / state.Self.Gamma.Product(LowerBound)),
            linear: static state => {
                Vector3 stops = state.Self.Exposure.Sum;
                return state.Self.Corrected(state.Self.Offset.Sum, 0f, new(float.Exp2(stops.X), float.Exp2(stops.Y), float.Exp2(stops.Z)),
                    0f, Metering.Light(state.Self.Pivot), state.Self.Contrast.Product(LowerBound));
            },
            video: static state => {
                Vector3 lift = state.Self.Lift.Sum;
                Vector3 scale = new Vector3(state.White - state.Self.PivotBlack)
                    / Nonzero(new Vector3(state.White) / Nonzero(state.Self.Gain.Product()) + lift - new Vector3(state.Self.PivotBlack));
                return state.Self.Corrected(
                    state.Self.Offset.Sum + lift, state.Self.PivotBlack, scale, state.Self.PivotBlack, state.White, Vector3.One / state.Self.Gamma.Product(LowerBound));
            });
        return correction.IsIdentity ? None : new ColorTransform.Primary(correction, working);
    }

    private PrimaryCorrection Corrected(Vector3 offset, float anchor, Vector3 scale, float low, float high, Vector3 power)
        => new(offset, anchor, scale, low, high, power, Saturation, Vibrance, float.Min(ClampBlack, ClampWhite), ClampWhite);

    private static Vector3 Nonzero(Vector3 value) => Vector3.ConditionalSelect(Vector3.IsZero(value), Vector3.One, value);
}

public sealed record GradingWheels(
    GradingRgbm Global, GradingRgbm Shadows, GradingRgbm Midtones, GradingRgbm Highlights, float ShadowsEnd, float HighlightsStart, float HighlightsWidth,
    float ShadowSaturation = 1f, float MidtoneSaturation = 1f, float HighlightSaturation = 1f) {
    public Option<ColorTransform> Graded(Gamut working)
        => ShadowSaturation is 1f && MidtoneSaturation is 1f && HighlightSaturation is 1f
            && Seq(Global, Shadows, Midtones, Highlights).ForAll(static wheel => wheel.Product() == Vector3.One)
            ? None
            : Some<ColorTransform>(new ColorTransform.Wheels(this, working));
}

public sealed record ColorDecisionList(ColorTransform.Cdl Correction, LutInput Input) : IEffect<ColorDecisionList>, IDomains<ColorDecisionList> {
    public static ColorDecisionList Default { get; } = new(
        new ColorTransform.Cdl(Vector3.One, Vector3.Zero, Vector3.One, 1f), new LutInput.Log(GradingLog.AgXAllocation));

    public static Seq<DomainRule<ColorDecisionList>> Domains { get; } = [
        .. Seq<(Expression<Func<ColorDecisionList, Vector3>> Member, Scale Limit)>(
                (state => state.Correction.Slope, Scale.Free.Within(0d, 4d)),
                (state => state.Correction.Offset, Scale.Free.Within(-1d, 1d)),
                (state => state.Correction.Power, Scale.Free.Within(0.1d, 4d)))
            .Bind(static row => DomainRule.Each(row.Member, _ => row.Limit, channel => channel.X, channel => channel.Y, channel => channel.Z)),
        DomainRule.Of(static (ColorDecisionList state) => state.Correction.Saturation, static _ => Scale.Free.Within(0d, 4d) with { Usual = Some((0d, 2d)) }),
    ];

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Correction == Default.Correction ? Option<EffectResult>.None
            : Input.Space.Map(space => EffectResult.Graded(input, space.Around(context.Encoding, Correction)));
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

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => EffectResult.Graded(input, Wheels.Graded(context.Working));
}

public sealed record ContrastGrade(
    [property: Range(0.01f, 4f), Usual(0.5d, 2d)] float Amount = 1f,
    [property: Description("Stops from middle gray where contrast turns")][property: Range(-7f, 7f)] float Pivot = 0f,
    [property: Range(-1f, 1f)] float Vibrance = 0f,
    [property: Range(0f, 4f)] float Saturation = 1f) : IEffect<ContrastGrade> {
    public static ContrastGrade Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => EffectResult.Graded(input, (GradingPrimary.Neutral(GradingStyle.Linear) with {
            Contrast = GradingRgbm.Unit with { Master = Amount },
            Pivot = Pivot,
            Vibrance = Vibrance,
            Saturation = Saturation,
        }).Graded(GradingStyle.Linear, context.Working));
}

public sealed record Levels(
    [property: Description("Scene light that becomes black")][property: Range(-1f, 1f), Usual(-0.2d, 0.2d)] float Black = 0f,
    [property: Description("Stops from black to scene light that becomes white")][property: Range(-8f, 8f)] float White = 0f) : IEffect<Levels> {
    public static Levels Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this == Default ? Option<EffectResult>.None
            : from gain in Fault.Unless(float.IsFinite(Black), ImagingReason.Range, Black).Map(_ => float.Exp2(-White))
              let offset = -Black * gain
              from finite in Fault.Unless(float.IsNormal(gain) && float.IsFinite(offset), ImagingReason.Range, White)
              select EffectResult.Graded(input,
                  new ColorTransform.Affine(Matrix4x4.CreateScale(gain) * Matrix4x4.CreateTranslation(new Vector3(offset))));
}

public sealed record SceneExposure([property: Range(-SceneExposure.Reach, SceneExposure.Reach), Usual(-4d, 4d)] float Stops = 0f) : IEffect<SceneExposure> {
    private const float Reach = 10f;

    public static SceneExposure Default { get; } = new();

    public static Fin<SceneExposure> Metered(Vector3 light, Gamut working)
        => -Metering.Stops(Vector3.Dot(working.Luminance, light)) switch {
            >= -Reach and <= Reach and var stops => new SceneExposure(stops),
            _ => Fault.Of(ImagingReason.Range, light),
        };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) => Stops is 0f ? None : Some<EffectResult>(input.Exposed(Stops));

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

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this == Default ? None : EffectResult.Graded(input, new ColorTransform.Affine(context.Working.Adapting(White.WhitePoint)));
}
