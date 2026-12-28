using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Linq.Expressions;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color.Grading;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GradingRgbm(float Red, float Green, float Blue, float Master) {
    public static GradingRgbm Zero { get; } = new(0f, 0f, 0f, 0f);
    public static GradingRgbm Unit { get; } = new(1f, 1f, 1f, 1f);

    internal Vector3 Sum => new Vector3(Red, Green, Blue) + new Vector3(Master);

    internal Vector3 Product(float lowerBound = float.NegativeInfinity) => Vector3.Max(new(Red, Green, Blue), new(lowerBound)) * float.Max(Master, lowerBound);

    internal static Seq<DomainRule<T>> Within<T>(Scale scale, params Seq<Expression<Func<T, GradingRgbm>>> members) where T : notnull
        => members.Bind(member => DomainRule.Each(
            member, _ => scale, static channel => channel.Red, static channel => channel.Green, static channel => channel.Blue, static channel => channel.Master));
}

[Description("Primary grade as OpenColorIO states it, with the controls each kind of signal has")]
public closed record GradingPrimary : IEffect<GradingPrimary> {
    [Description("Scene light, in stops")]
    public sealed record Linear : GradingPrimary, IDomains<Linear> {
        public static Seq<DomainRule<Linear>> Domains { get; } = GradingRgbm.Within<Linear>(Scale.Free.Within(-10d, 10d), static state => state.Exposure)
            + GradingRgbm.Within<Linear>(Scale.Free.Within(-1d, 1d) with { Usual = Some((-0.2d, 0.2d)) }, static state => state.Offset, static state => state.Lift)
            + GradingRgbm.Within<Linear>(Scale.Free.Within(LowerBound, 4d), static state => state.Contrast);

        public GradingRgbm Exposure { get; init; } = GradingRgbm.Zero;
        public GradingRgbm Offset { get; init; } = GradingRgbm.Zero;
        [Description("Light added to black, which fades out toward 1")] public GradingRgbm Lift { get; init; } = GradingRgbm.Zero;
        public GradingRgbm Contrast { get; init; } = GradingRgbm.Unit;
        [Description("Stops from middle gray where contrast turns")] public float Pivot { get; init; }
    }

    [Description("A logarithmic signal, where brightness counts in printer points")]
    public sealed record Log : GradingPrimary, IDomains<Log> {
        public static Seq<DomainRule<Log>> Domains { get; } = GradingRgbm.Within<Log>(Scale.Free.Within(-100d, 100d), static state => state.Brightness)
            + GradingRgbm.Within<Log>(Scale.Free.Within(LowerBound, 4d), static state => state.Contrast, static state => state.Gamma);

        public GradingRgbm Brightness { get; init; } = GradingRgbm.Zero;
        public GradingRgbm Contrast { get; init; } = GradingRgbm.Unit;
        public GradingRgbm Gamma { get; init; } = GradingRgbm.Unit;
        public float Pivot { get; init; } = -0.2f;
        public float PivotBlack { get; init; }
        public float PivotWhite { get; init; } = 1f;
        [Description("Signal the controls act on")] public LutInput Input { get; init; } = LutInput.Log.Default;
    }

    [Description("The signal of a display, by lift, gamma and gain")]
    public sealed record Video : GradingPrimary, IDomains<Video> {
        public static Seq<DomainRule<Video>> Domains { get; } = GradingRgbm.Within<Video>(Scale.Free.Within(-1d, 1d) with { Usual = Some((-0.2d, 0.2d)) }, static state => state.Lift, static state => state.Offset)
            + GradingRgbm.Within<Video>(Scale.Free.Within(LowerBound, 4d) with { Usual = Some((0.5d, 1.5d)) }, static state => state.Gamma, static state => state.Gain);

        public GradingRgbm Lift { get; init; } = GradingRgbm.Zero;
        public GradingRgbm Gamma { get; init; } = GradingRgbm.Unit;
        public GradingRgbm Gain { get; init; } = GradingRgbm.Unit;
        public GradingRgbm Offset { get; init; } = GradingRgbm.Zero;
        public float PivotBlack { get; init; }
        public float PivotWhite { get; init; } = 1f;
        [Description("Signal the controls act on")] public LutInput Input { get; init; } = LutInput.Encoded.Default;
    }

    private const float LowerBound = 0.01f;

    public static GradingPrimary Default { get; } = new Video();

    [Range(0f, 4f)] public float Saturation { get; init; } = 1f;
    [Range(-1f, 1f)] public float Vibrance { get; init; }
    [Description("Share of the hue a power on each channel keeps")][Range(0f, 1f)] public float PreserveHue { get; init; }
    public float ClampBlack { get; init; } = float.NegativeInfinity;
    public float ClampWhite { get; init; } = float.PositiveInfinity;

    [Description("The grade on a signal of its own kind, one matrix where it only scales and offsets")]
    public Option<ColorTransform> Graded(Gamut working) {
        return this switch {
            Linear { Exposure.Sum: var stops } linear => Corrected(
                linear.Offset.Sum, 0f, new(float.Exp2(stops.X), float.Exp2(stops.Y), float.Exp2(stops.Z)), 0f, Metering.Light(linear.Pivot), linear.Contrast.Product(LowerBound), linear.Lift.Sum),
            Log log => Corrected(
                log.Brightness.Sum * (6.25f / 1023f), 0.5f + log.Pivot * 0.5f, log.Contrast.Product(),
                log.PivotBlack, float.Max(log.PivotWhite, log.PivotBlack + LowerBound), Vector3.One / log.Gamma.Product(LowerBound)),
            Video video => Lifted(video, video.Lift.Sum, video.PivotBlack, float.Max(video.PivotWhite, video.PivotBlack + LowerBound)),
        };

        Option<ColorTransform> Lifted(Video video, Vector3 lift, float black, float white)
            => Corrected(
                video.Offset.Sum + lift, black, new Vector3(white - black) / Nonzero(new Vector3(white) / Nonzero(video.Gain.Product()) + lift - new Vector3(black)),
                black, white, Vector3.One / video.Gamma.Product(LowerBound));

        Option<ColorTransform> Corrected(Vector3 offset, float anchor, Vector3 scale, float black, float white, Vector3 power, Vector3 raised = default)
            => raised == Vector3.Zero && Saturation is 1f && Vibrance is 0f && ClampBlack is float.NegativeInfinity && ClampWhite is float.PositiveInfinity && power == Vector3.One
                ? offset == Vector3.Zero && scale == Vector3.One ? None
                    : new ColorTransform.Affine(Matrix4x4.CreateScale(scale) * Matrix4x4.CreateTranslation((offset - new Vector3(anchor)) * scale + new Vector3(anchor)))
                : new ColorTransform.Primary(offset, anchor, scale, black, white, power, Saturation, Vibrance, float.Min(ClampBlack, ClampWhite), ClampWhite, working) {
                    Lift = raised, PreserveHue = PreserveHue,
                };

        static Vector3 Nonzero(Vector3 value) => Vector3.ConditionalSelect(Vector3.IsZero(value), Vector3.One, value);
    }

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this switch {
            Linear => Fin.Succ(EffectResult.Graded(input, Graded(context.Working))),
            Log { Input: var signal } => Graded(input, context, signal),
            Video { Input: var signal } => Graded(input, context, signal),
        };

    private Fin<Option<EffectResult>> Graded(Picture input, EffectContext context, LutInput signal)
        => signal.Space.Map(space => EffectResult.Graded(input, Graded(space.Encoding.Gamut).Map(step => space.Around(context.Encoding, step))));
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

public sealed record ColorWheels(GradingRgbm Global, GradingRgbm Shadows, GradingRgbm Midtones, GradingRgbm Highlights) : IEffect<ColorWheels>, IDomains<ColorWheels> {
    public static ColorWheels Default { get; } = new(GradingRgbm.Unit, GradingRgbm.Unit, GradingRgbm.Unit, GradingRgbm.Unit);

    public static Seq<DomainRule<ColorWheels>> Domains { get; } = GradingRgbm.Within<ColorWheels>(Scale.Free.Within(0d, 4d) with { Usual = Some((0.5d, 1.5d)) },
        static state => state.Global, static state => state.Shadows, static state => state.Midtones, static state => state.Highlights);

    [Description("Light where the shadows have faded into the midtones")]
    [Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] public float ShadowsEnd { get; init; } = 0.333f;
    [Description("Light where the highlights begin")]
    [Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] public float HighlightsStart { get; init; } = 0.55f;
    [Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] public float HighlightsWidth { get; init; } = 0.45f;
    [Range(0f, 4f), Usual(0d, 2d)] public float ShadowSaturation { get; init; } = 1f;
    [Range(0f, 4f), Usual(0d, 2d)] public float MidtoneSaturation { get; init; } = 1f;
    [Range(0f, 4f), Usual(0d, 2d)] public float HighlightSaturation { get; init; } = 1f;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this is { ShadowSaturation: 1f, MidtoneSaturation: 1f, HighlightSaturation: 1f } && Seq(Global, Shadows, Midtones, Highlights).ForAll(static wheel => wheel.Product() == Vector3.One)
            ? Option<EffectResult>.None : EffectResult.Graded(input, new ColorTransform.Wheels(this, context.Working));
}

public sealed record PrimaryGrade(
    [property: Range(0.01f, 4f), Usual(0.5d, 2d)] float Contrast = 1f,
    [property: Description("Stops from middle gray where contrast turns")][property: Range(-7f, 7f)] float Pivot = 0f,
    [property: Range(-1f, 1f)] float Vibrance = 0f,
    [property: Range(0f, 4f)] float Saturation = 1f,
    [property: Description("Scene light that becomes black")][property: Range(-1f, 1f), Usual(-0.2d, 0.2d)] float Black = 0f,
    [property: Description("Stops from black to scene light that becomes white")][property: Range(-8f, 8f)] float White = 0f) : IEffect<PrimaryGrade> {
    public static PrimaryGrade Default { get; } = new();

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => EffectResult.Graded(input, new GradingPrimary.Linear {
            Offset = GradingRgbm.Zero with { Master = -Black },
            Exposure = GradingRgbm.Zero with { Master = -White },
            Contrast = GradingRgbm.Unit with { Master = Contrast },
            Pivot = Pivot,
            Vibrance = Vibrance,
            Saturation = Saturation,
        }.Graded(context.Working));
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
            static _ => new Scale(new Notation.Physical(TemperatureUnit.Kelvin)) { Curve = new ScaleCurve.Log(), Usual = Some((2500d, 10500d)) }.Within(1d, 40000d)),
        DomainRule.Of(static (WhiteBalance state) => state.White.Duv, static _ => Scale.Free.Within(-0.05d, 0.05d) with { Step = 0.0001d }),
    ];

    public static Seq<EffectLook<WhiteBalance>> Looks { get; } =
        StandardObserver.Illuminants.Map(static illuminant => new EffectLook<WhiteBalance>(illuminant.Name, Of(illuminant)));

    public static WhiteBalance Of(Illuminant illuminant) => new(illuminant.GetWhitePoint(Observer.Degree2).Temperature);

    public static Fin<WhiteBalance> Neutral(Vector3 light, Gamut working) => working.Temperature(light).Map(static white => new WhiteBalance(white));

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => this == Default ? None : EffectResult.Graded(input, new ColorTransform.Affine(context.Working.Adapting(White.WhitePoint)));
}
