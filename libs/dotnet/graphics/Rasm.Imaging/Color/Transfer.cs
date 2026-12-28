using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Text;
using MathNet.Numerics;
using Rasm.Imaging.Shading;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record LowerSegment {
    public sealed record Logarithmic(float Joint, LogCurve Curve) : LowerSegment;

    public sealed record Power(float Joint, float Scale, float Shift, float Exponent) : LowerSegment;
}

[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<ImagingReason>>]
public closed partial record Transfer : IConvertible<string> {
    public sealed record Linear : Transfer;

    public sealed record Gamma : Transfer {
        internal Gamma(float exponent, float offset = 0f, Option<string> key = default) => (Exponent, Offset, Key) = (exponent, offset, key);

        public static Gamma Srgb { get; } = new(2.4f, 0.055f, "srgb");
        public static Gamma Rec1886 { get; } = new(2.4f);
        public static Gamma Rec709 { get; } = new(1f / 0.45f, 0.099f, "rec709");

        public float Exponent { get; }
        public float Offset { get; }
        internal Option<string> Key { get; }

        internal (float Scale, float Shift, float Slope, float Joint) Curve
            => ExponentStyle.Joint(new(Exponent), new(Offset)) switch {
                _ when Offset is 0f => (1f, 0f, 0f, 0f),
                var (knee, slope) => (1f / (1f + Offset), Offset / (1f + Offset), slope.X, knee.X),
            };

        internal (Func<float, float> Light, Func<float, float> Signal) Functions {
            get {
                (float scale, float shift, float slope, float joint) = Curve;
                return (
                    signal => signal >= joint ? float.Pow(float.Max(scale * signal + shift, 0f), Exponent) : slope * signal,
                    light => light >= slope * joint ? (float.Pow(light, 1f / Exponent) - shift) / scale : slope is 0f ? 0f : light / slope);
            }
        }

        public static Fin<Gamma> Of(float exponent, float offset = 0f)
            => Fault.Unless(
                    float.IsFinite(exponent) && float.IsFinite(offset) && exponent > 0f && offset >= 0f
                    && (offset is 0f
                        || (exponent > 1f && ExponentStyle.Joint(new(exponent), new(offset)) is var (knee, slope) && float.IsFinite(knee.X) && float.IsFinite(slope.X))),
                    ImagingReason.Range, (exponent, offset))
                .Map(_ => Seq(Srgb, Rec709, Rec1886).Find(known => (known.Exponent, known.Offset) == (exponent, offset)).IfNone(() => new Gamma(exponent, offset)));
    }

    public sealed record Pq : Transfer {
        private Pq(DynamicRange range) => Luminance = Levels(range);

        public static Pq High { get; } = new(DynamicRange.High);
        internal static Pq Standard { get; } = new(DynamicRange.Standard);

        public static Fin<Pq> Of(DynamicRange range) => Displayed(range).Map(static displayed => new Pq(displayed));
    }

    public sealed record Hlg : Transfer {
        private static readonly DynamicRange s_scene = new(DynamicRange.High.WhiteLuminance, DynamicRange.High.MaxLuminance, 0d, hlgWhiteLevel: 1d);

        private Hlg(DynamicRange range) => Luminance = Levels(range);

        public static Hlg High { get; } = new(DynamicRange.High);
        internal static Hlg Standard { get; } = new(DynamicRange.Standard);

        public static Fin<Hlg> Of(DynamicRange range) => Displayed(range).Map(static displayed => new Hlg(displayed));

        private (float Scale, float Offset) BlackSignalAdjustment(bool decode) {
            double lift = double.Sqrt(3d * double.Pow(Luminance.Black / Luminance.Peak, 1d / SystemGamma));
            double span = 1d - lift;
            return decode ? ((float)span, (float)lift) : ((float)(1d / span), (float)(-lift / span));
        }

        private double SystemGamma => (Luminance.Peak / DynamicRange.High.MaxLuminance) switch {
            >= 0.4d and <= 2d and var peak => double.FusedMultiplyAdd(0.42d, double.Log10(peak), 1.2d),
            var peak => 1.2d * double.Pow(1.111d, double.Log2(peak)),
        };

        internal (Func<Vector3, Vector3> Light, Func<Vector3, Vector3> Signal) Response(Vector3 weights) {
            double gamma = SystemGamma;
            (float decodeScale, float decodeOffset) = BlackSignalAdjustment(decode: true);
            (float encodeScale, float encodeOffset) = BlackSignalAdjustment(decode: false);
            float scale = (float)(Luminance.White / Luminance.Peak);
            Func<Vector3, Vector3> light = Channels(static code => (float)RgbModels.Rec2100Hlg.ToLinear(code, s_scene));
            Func<Vector3, Vector3> signal = Channels(static scene => (float)RgbModels.Rec2100Hlg.FromLinear(scene, s_scene));
            return (
                code => Adapt(light(Vector3.Max(Vector3.FusedMultiplyAdd(new(decodeScale), code, new(decodeOffset)), Vector3.Zero)), gamma) / scale,
                color => Vector3.FusedMultiplyAdd(new(encodeScale), signal(Adapt(Vector3.Max(color, Vector3.Zero) * scale, 1d / gamma)), new(encodeOffset)));

            Vector3 Adapt(Vector3 color, double power) => Vector3.Dot(color, weights) switch {
                > 0f and var luminance => color / luminance * (float)double.Pow(luminance, power),
                _ => Vector3.Zero,
            };
        }
    }

    public sealed record Log : Transfer {
        private Log(string key, LogCurve curve, Option<LowerSegment> segment = default, bool clipped = false) => (Key, Curve, Lower, Clipped) = (key, curve, segment, clipped);

        public static Log AcesCc { get; } = new("acescc", new(2f, new(1f / 17.52f), new(9.72f / 17.52f), Vector3.One, Vector3.Zero),
            new LowerSegment.Logarithmic(float.ScaleB(1f, -15), new(2f, new(1f / 17.52f), new(9.72f / 17.52f), new(0.5f), new(float.ScaleB(1f, -16)))), clipped: true);
        public static Log AcesCct { get; } = new("acescct", LogCurve.Of(2f, new(1f / 17.52f), new(9.72f / 17.52f), Vector3.One, Vector3.Zero, new(1f / 128f)));
        internal static Log Log100 { get; } = new("log100", new(10f, new(0.5f), Vector3.One, Vector3.One, Vector3.Zero));
        internal static Log Log100Sqrt { get; } = new("log100-sqrt", new(10f, new(0.4f), Vector3.One, Vector3.One, Vector3.Zero));

        internal static Seq<Log> Curves { get; }

        static Log() {
            double offset = (1d - 0.075d) / (16d * (0.7107d + 1.2359d * double.Log(128d * 16d)));
            double slope = (1d - 0.075d) / SpecialFunctions.Log1p(128d / offset);
            Curves = [
                AcesCc, AcesCct, Log100, Log100Sqrt,
                new("arri-logc3", LogCurve.Of(10f, new(0.247189638318671f), new(0.385536998692443f), new(5.55555555555556f), new(0.0522722750251688f), new(0.0105909904954696f))),
                new("arri-logc4", LogCurve.Of(2f, new(0.0647954196341293f), new(-0.295908392682586f), new(2231.82630906769f), new(64f), new(-0.0180569961199113f))),
                new("sony-slog2", LogCurve.Of(10f, new(0.432699f * 876f / 1023f), new(0.646596f * 876f / 1023f + 64f / 1023f), new(155f / (219f * 0.9f)),
                    new(0.037584f), Vector3.Zero)),
                new("sony-slog3", LogCurve.Of(10f, new(261.5f / 1023f), new(420f / 1023f), new(1f / 0.19f), new(0.01f / 0.19f), new(0.01125f),
                    new Vector3((171.2102946929f - 95f) / 0.01125f / 1023f))),
                new("canon-log2", new(10f, new(0.24136077f), new(0.092864125f), new(87.099375f / 0.9f), Vector3.One),
                    new LowerSegment.Logarithmic(0f, new LogCurve(10f, new(-0.24136077f), new(0.092864125f), new(-87.099375f / 0.9f), Vector3.One))),
                new("canon-log3", LogCurve.Of(10f, new(0.36726845f), new(0.12240537f), new(14.98325f / 0.9f), Vector3.One, new(0.014f * 0.9f), new Vector3(1.9754798f / 0.9f)),
                    new LowerSegment.Logarithmic(-0.014f * 0.9f, new LogCurve(10f, new(-0.36726845f), new(0.12783901f), new(-14.98325f / 0.9f), Vector3.One))),
                new("red-log3g10", LogCurve.Of(10f, new(0.224282f), Vector3.Zero, new(155.975327f), new(0.01f * 155.975327f + 1f), new(-0.01f))),
                new("panasonic-vlog", LogCurve.Of(10f, new(0.241514f), new(0.598206f), Vector3.One, new(0.00873f), new(0.01f))),
                new("fujifilm-flog", LogCurve.Of(10f, new(0.344676f), new(0.790453f), new(0.555556f), new(0.009468f), new(0.00089f), new Vector3(8.735631f))),
                new("fujifilm-flog2", LogCurve.Of(10f, new(0.245281f), new(0.384316f), new(5.555556f), new(0.064829f), new(0.000889f), new Vector3(8.799461f))),
                new("dji-dlog", LogCurve.Of(10f, new(0.256662970719888f), new(0.58455504907396f), new(0.9892f), new(0.0108f), new(0.00758078675f))),
                new("gopro-protune", new(113f, Vector3.One, Vector3.Zero, new(112f), Vector3.One)),
                new("nikon-nlog", new(float.E, new(150f / 1023f), new(619f / 1023f), Vector3.One, Vector3.Zero), new LowerSegment.Power(0.328f, 650f / 1023f, 0.0075f, 1f / 3f)),
                new("apple-log", new(2f, new(0.08550479f), new(0.69336945f), Vector3.One, new(0.00964052f)), new LowerSegment.Power(0.01f, 47.28711236f, 0.05641088f, 2f)),
                new("blackmagic-film-gen5", LogCurve.Of(float.E, new(0.0869287606549122f), new(0.530013339229194f), Vector3.One, new(0.00549407243225781f), new(0.005f))),
                new("davinci-intermediate", LogCurve.Of(2f, new(0.07329248f), new(0.07329248f * 7f), Vector3.One, new(0.0075f), new(0.00262409f), new Vector3(10.44426855f))),
                new("filmlight-tlog", LogCurve.Of(float.E, new((float)slope), new((float)(1d - slope * double.Log(128d + offset))), Vector3.One, new((float)offset), Vector3.Zero)),
            ];
        }

        internal string Key { get; }
        public LogCurve Curve { get; }
        internal Option<LowerSegment> Lower { get; }
        internal bool Clipped { get; }

        internal (Func<float, float> Light, Func<float, float> Signal) Functions {
            get {
                (Func<float, float> Light, Func<float, float> Signal) curve = Lower.Fold(Logarithmic(Curve), static (high, segment) => segment switch {
                    LowerSegment.Logarithmic log => Joined(high, Logarithmic(log.Curve), log.Joint),
                    LowerSegment.Power power => Joined(high, (
                        signal => float.Pow(float.Max(signal / power.Scale, 0f), 1f / power.Exponent) - power.Shift,
                        light => power.Scale * float.Pow(float.Max(light + power.Shift, 0f), power.Exponent)), power.Joint),
                });
                return Clipped ? (signal => float.Clamp(curve.Light(signal), 0f, (float)Half.MaxValue), light => curve.Signal(float.Max(light, 0f))) : curve;
            }
        }

        private static (Func<float, float> Light, Func<float, float> Signal) Logarithmic(LogCurve curve) {
            float slope = curve.LogSideSlope.X / float.Log2(curve.Base);
            float Light(float signal) => (float.Exp2((signal - curve.LogSideOffset.X) / slope) - curve.LinSideOffset.X) / curve.LinSideSlope.X;
            float Signal(float light) => slope * float.Log2(float.Max(curve.LinSideSlope.X * light + curve.LinSideOffset.X, float.ScaleB(1f, -126))) + curve.LogSideOffset.X;
            (Func<float, float> Light, Func<float, float> Signal) response = (Light, Signal);
            return curve.Camera.Fold(response, static (high, camera) => {
                float joint = camera.LinSideBreak.X;
                float code = high.Signal(joint);
                float gain = camera.LinearSlope.X;
                return (signal => signal <= code ? (signal - code) / gain + joint : high.Light(signal),
                    light => light <= joint ? code + gain * (light - joint) : high.Signal(light));
            });
        }

        private static (Func<float, float> Light, Func<float, float> Signal) Joined(
            (Func<float, float> Light, Func<float, float> Signal) high, (Func<float, float> Light, Func<float, float> Signal) low, float joint) {
            float code = high.Signal(joint);
            return (signal => signal < code ? low.Light(signal) : high.Light(signal), light => light < joint ? low.Signal(light) : high.Signal(light));
        }
    }

    private protected (double White, double Peak, double Black, double HlgWhite) Luminance { get; init; } = Levels(DynamicRange.Standard);

    public DynamicRange Range
        => Luminance == Levels(DynamicRange.Standard) ? DynamicRange.Standard
            : Luminance == Levels(DynamicRange.High) ? DynamicRange.High
            : new(Luminance.White, Luminance.Peak, Luminance.Black, Luminance.HlgWhite);

    private static (double White, double Peak, double Black, double HlgWhite) Levels(DynamicRange range) => (range.WhiteLuminance, range.MaxLuminance, range.MinLuminance, range.HlgWhiteLevel);

    private static Fin<DynamicRange> Displayed(DynamicRange range)
        => Fault.Unless(
                double.IsNormal(range.WhiteLuminance) && double.IsNormal(range.MaxLuminance) && range.WhiteLuminance > 0d && range.MaxLuminance > 0d
                    && range.MinLuminance >= 0d && range.MinLuminance < range.MaxLuminance && range.HlgWhiteLevel is > 0d and <= 1d,
                ImagingReason.Range, (range.WhiteLuminance, range.MaxLuminance, range.MinLuminance, range.HlgWhiteLevel))
            .Map(_ => range);

    // --- [SIGNAL]

    public ColorTransform Encode => Transform(decode: false, Gamut.Rec2020);

    public ColorTransform Decode => Transform(decode: true, Gamut.Rec2020);

    internal ColorTransform Transform(bool decode, Gamut working)
        => this switch {
            Linear => ColorTransform.Of([]),
            Gamma gamma => new ColorTransform.Exponent(
                gamma.Offset > 0f ? ExponentStyle.MonCurve : ExponentStyle.Basic, new(gamma.Exponent), new(gamma.Offset), Inverted: !decode),
            Log { Lower.IsNone: true } log => new ColorTransform.Log(log.Curve, Inverted: decode),
            Hlg => new ColorTransform.Transfer(this, Inverted: decode) { Working = working },
            Log or Pq => new ColorTransform.Transfer(this, Inverted: decode),
        };

    [Description("The signal as a kernel of the caller's own reads it, HLG over the luminance of these primaries")]
    public shading_transfer Parameters(Gamut working) {
        Dynamic_range_parameters range = new() { white = (float)Luminance.White, peak = (float)Luminance.Peak };
        return this switch {
            Linear => default,
            Gamma gamma => new() { law = shading_transfer_law.power, exponent = new(gamma.Exponent), offset = new(gamma.Offset) },
            Pq => new() { law = shading_transfer_law.pq, range = range },
            Hlg => new() { law = shading_transfer_law.hlg, range = range, black = (float)Luminance.Black, luminance = working.Luminance },
            Log log => log.Lower.Fold(new shading_transfer {
                law = shading_transfer_law.logarithmic, logarithm = log.Curve.Parameters(),
                below = log.Clipped ? shading_transfer_below.clipped : shading_transfer_below.continued, greatest = log.Clipped ? (float)Half.MaxValue : 0f,
            }, static (curve, segment) => segment switch {
                LowerSegment.Logarithmic lower => curve with { segment = shading_transfer_segment.logarithmic, joint = lower.Joint, lower = lower.Curve.Parameters() },
                LowerSegment.Power lower => curve with { segment = shading_transfer_segment.power, joint = lower.Joint, power = new(lower.Scale, lower.Shift, lower.Exponent) },
            }),
        };
    }

    internal (Func<Vector3, Vector3> Light, Func<Vector3, Vector3> Signal) Response(Gamut working) => s_responses((this, working));

    private static readonly Func<(Transfer Function, Gamut Working), (Func<Vector3, Vector3> Light, Func<Vector3, Vector3> Signal)> s_responses
        = memo(static (Func<Vector3, Vector3> Light, Func<Vector3, Vector3> Signal) ((Transfer Function, Gamut Working) encoding) => encoding.Function switch {
            Gamma gamma => Channels(gamma.Functions),
            Pq { Range: var range } => Channels((
                signal => (float)RgbModels.Rec2100Pq.ToLinear(float.Clamp(signal, 0f, 1f), range),
                light => (float)RgbModels.Rec2100Pq.FromLinear(double.Clamp(light, 0d, 10_000d / range.WhiteLuminance), range))),
            Hlg hlg => hlg.Response(encoding.Working.Luminance),
            Log log => Channels(log.Functions),
            Linear => (identity, identity),
        });

    private static (Func<Vector3, Vector3> Light, Func<Vector3, Vector3> Signal) Channels((Func<float, float> Light, Func<float, float> Signal) pair)
        => (Channels(pair.Light), Channels(pair.Signal));

    private static Func<Vector3, Vector3> Channels(Func<float, float> curve) => color => new(curve(color.X), curve(color.Y), curve(color.Z));

    // --- [TEXT]

    private const string GammaForm = "gamma";
    private const string PqForm = "pq";
    private const string HlgForm = "hlg";

    public static Seq<Transfer> Known { get; } = [new Linear(), Gamma.Srgb, Gamma.Rec709, Gamma.Rec1886, Pq.High, Hlg.High, Pq.Standard, Hlg.Standard, .. Log.Curves];

    private static readonly FrozenDictionary<string, Transfer> s_named = Known.ToFrozenDictionary(static transfer => transfer.ToValue(), StringComparer.Ordinal);

    public string ToValue()
        => this switch {
            Linear => "linear",
            Gamma gamma => gamma.Key.IfNone(() => gamma.Offset is 0f
                ? string.Create(CultureInfo.InvariantCulture, $"{GammaForm}:{gamma.Exponent}")
                : string.Create(CultureInfo.InvariantCulture, $"{GammaForm}:{gamma.Exponent}:{gamma.Offset}")),
            Pq or Hlg => string.Create(CultureInfo.InvariantCulture, $"{(this is Pq ? PqForm : HlgForm)}:{Luminance.White}:{Luminance.Peak}:{Luminance.Black}:{Luminance.HlgWhite}"),
            Log log => log.Key,
        };

    public static Fin<Transfer> Read(string value)
        => s_named.TryGetValue(value, out Transfer? named) ? named
            : value.Split(':') switch {
                [GammaForm, .. { Length: 1 or 2 } levels] => toSeq(levels).Traverse(Number<float>).As()
                    .Bind(static read => Gamma.Of(read[0], read.Tail.Head.IfNone(0f))).Map(static Transfer (gamma) => gamma),
                [(PqForm or HlgForm) and var form, .. { Length: >= 1 and <= 4 } levels] => toSeq(levels).Traverse(Number<double>).As().Bind(read => {
                    DynamicRange defaults = DynamicRange.High;
                    DynamicRange range = new(read[0], read.At(1).IfNone(defaults.MaxLuminance), read.At(2).IfNone(defaults.MinLuminance), read.At(3).IfNone(defaults.HlgWhiteLevel));
                    return form is PqForm ? Pq.Of(range).Map(static Transfer (pq) => pq) : Hlg.Of(range).Map(static Transfer (hlg) => hlg);
                }),
                [GammaForm or PqForm or HlgForm, ..] => Fault.Of(ImagingReason.Malformed, value),
                _ => Fault.Of(ImagingReason.Missing, value),
            };

    public static Fault<ImagingReason>? Validate(string? value, IFormatProvider? provider, out Transfer? item) {
        (Fault<ImagingReason>? rejection, item) = Fault.Validate(value, Read, ImagingReason.Malformed);
        return rejection;
    }

    protected virtual bool PrintMembers(StringBuilder builder) => builder.Append(ToValue()).Length > 0;

    internal static Fin<T> Number<T>(string text) where T : INumberBase<T>
        => T.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out T? number) ? number : Fault.Of(ImagingReason.Malformed, text);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Metering {
    public const float MiddleGray = 0.18f;

    public static float Light(double stops) => (float)(MiddleGray * double.Exp2(stops));

    public static float Stops(float light) => float.Log2(float.MaxNumber(light, 0f) / MiddleGray);
}
