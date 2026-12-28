using System.ComponentModel;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics;
using System.Text;
using Rasm.Imaging.Shading;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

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

    [Description("A curve whose equal steps of code multiply the light, as cameras record it and grades hold it. Each stands under one name")]
    public sealed record Log : Transfer {
        private Log(Preset<shading_transfer> named) => (Key, Stated) = (named.Key.Replace('_', '-'), named.Value);

        public static Log AcesCc { get; } = new(TransferPresets.Acescc);
        public static Log AcesCct { get; } = new(TransferPresets.Acescct);
        internal static Log Log100 { get; } = Decades("log100", "Logarithm over a range of 100 to 1", 0.5f);
        internal static Log Log100Sqrt { get; } = Decades("log100_sqrt", "Logarithm over a range of 316 to 1", 0.4f);

        [Description("Curves of cameras and of grading, with their titles and who publishes them")]
        public static Seq<Preset<Log>> Presets { get; } = TransferPresets.All.Map(static preset => preset.Map(_ => new Log(preset))).Strict();

        [Description("The name people pick a curve by and files hold")]
        internal string Key { get; }
        internal shading_transfer Stated { get; }
        public LogCurve Curve => LogCurve.Of(Stated.logarithm);

        public bool Equals([NotNullWhen(true)] Log? other) => other is not null && string.Equals(Key, other.Key, StringComparison.Ordinal);

        public override int GetHashCode() => StringComparer.Ordinal.GetHashCode(Key);

        internal (Func<float, float> Light, Func<float, float> Signal) Functions {
            get {
                shading_transfer stated = Stated;
                (Func<float, float> Light, Func<float, float> Signal) high = Logarithmic(stated.logarithm);
                (Func<float, float> Light, Func<float, float> Signal) curve = stated.segment switch {
                    shading_transfer_segment.none => high,
                    shading_transfer_segment.logarithmic => Joined(high, Logarithmic(stated.lower), stated.joint),
                    shading_transfer_segment.power => Joined(high, (
                        signal => float.Pow(float.Max(signal / stated.power.X, 0f), 1f / stated.power.Z) - stated.power.Y,
                        light => stated.power.X * float.Pow(float.Max(light + stated.power.Y, 0f), stated.power.Z)), stated.joint),
                };
                (Func<float, float> Light, Func<float, float> Signal) bounded = stated.greatest > 0f ? (signal => float.Min(curve.Light(signal), stated.greatest), curve.Signal) : curve;
                return stated.below switch {
                    shading_transfer_below.continued => bounded,
                    shading_transfer_below.clipped => (signal => float.Max(bounded.Light(signal), 0f), light => bounded.Signal(float.Max(light, 0f))),
                    shading_transfer_below.mirrored => (signal => float.CopySign(bounded.Light(float.Abs(signal)), signal), light => float.CopySign(bounded.Signal(float.Abs(light)), light)),
                    shading_transfer_below.kept => (signal => signal < 0f ? signal : bounded.Light(signal), light => light < 0f ? light : bounded.Signal(light)),
                };
            }
        }

        private static Log Decades(string key, string title, float slope)
            => new(new Preset<shading_transfer>(key, title, new() {
                law = shading_transfer_law.logarithmic, logarithm = new LogCurve(10f, new(slope), Vector3.One, Vector3.One, Vector3.Zero).Parameters(),
            }));

        private static (Func<float, float> Light, Func<float, float> Signal) Logarithmic(shading_log_curve curve) {
            (float slope, float offset, float scale, float shift) = (curve.log2_slope.X, curve.log_side_offset.X, curve.linear_side_slope.X, curve.linear_side_offset.X);
            (float joint, float gain) = (curve.linear_side_break.X, curve.linear_slope.X);
            float Light(float signal) => (float.Exp2((signal - offset) / slope) - shift) / scale;
            float Signal(float light) => slope * float.Log2(float.Max(scale * light + shift, float.ScaleB(1f, -126))) + offset;
            float code = Signal(joint);
            (Func<float, float> Light, Func<float, float> Signal) response = (Light, Signal);
            return curve.has_camera is 0u ? response : (
                signal => signal <= code ? (signal - code) / gain + joint : Light(signal),
                light => light <= joint ? code + gain * (light - joint) : Signal(light));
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
            Log { Stated: { segment: shading_transfer_segment.none, below: shading_transfer_below.continued, greatest: 0f } } log => new ColorTransform.Log(log.Curve, Inverted: decode),
            Hlg => new ColorTransform.Transfer(this, Inverted: decode) { Working = working },
            Log or Pq => new ColorTransform.Transfer(this, Inverted: decode),
        };

    [Description("The signal as a kernel of the caller's own reads it, HLG over the luminance of these primaries")]
    public shading_transfer Parameters(Gamut working) {
        shading_dynamic_range range = new() { white = (float)Luminance.White, peak = (float)Luminance.Peak };
        return this switch {
            Linear => default,
            Gamma gamma => new() { law = shading_transfer_law.power, exponent = new(gamma.Exponent), offset = new(gamma.Offset) },
            Pq => new() { law = shading_transfer_law.pq, range = range },
            Hlg => new() { law = shading_transfer_law.hlg, range = range, black = (float)Luminance.Black, luminance = working.Luminance },
            Log log => log.Stated,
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

    public static Seq<Transfer> Known { get; } = [new Linear(), Gamma.Srgb, Gamma.Rec709, Gamma.Rec1886, Pq.High, Hlg.High, Pq.Standard, Hlg.Standard, .. Log.Presets.Map(static preset => preset.Value), Log.Log100, Log.Log100Sqrt];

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
