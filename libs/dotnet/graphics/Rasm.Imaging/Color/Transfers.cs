using System.Buffers.Binary;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using SixLabors.ImageSharp.ColorProfiles;
using SixLabors.ImageSharp.Metadata.Profiles.Cicp;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record LowerSegment {
    public sealed record Logarithmic(float Joint, LogCurve Curve) : LowerSegment;

    public sealed record Power(float Joint, float Scale, float Shift, float Exponent) : LowerSegment;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
[ObjectFactory<string>(UseForSerialization = SerializationFrameworks.SystemTextJson)]
[ValidationError<Fault<ImagingReason>>]
public abstract partial record Transfer : IConvertible<string> {

    // --- [SIGNAL]

    private protected (double White, double Peak) Luminance { get; init; } = (DynamicRange.Standard.WhiteLuminance, DynamicRange.Standard.MaxLuminance);

    public DynamicRange Range => new(Luminance.White, Luminance.Peak, DynamicRange.High.MinLuminance);
    public virtual ColorTransform Encode => new ColorTransform.Transfer(this);
    public ColorTransform Decode => Encode.Inverse().ThrowIfFail();

    // --- [TEXT]

    private const string GammaForm = "gamma";
    private const string PqForm = "pq";
    private const string HlgForm = "hlg";

    private static readonly FrozenDictionary<string, Transfer> s_named =
        ((Seq<Transfer>)[new Linear(), Gamma.Srgb, Gamma.Rec709, new AcesCc(), .. Log.Known]).ToFrozenDictionary(static transfer => transfer.ToValue(), StringComparer.Ordinal);

    public string ToValue() => Switch(
        linear: static _ => "linear",
        gamma: static gamma => gamma.Key.IfNone(() => gamma.Offset is 0f
            ? string.Create(CultureInfo.InvariantCulture, $"{GammaForm}:{gamma.Exponent}")
            : string.Create(CultureInfo.InvariantCulture, $"{GammaForm}:{gamma.Exponent}:{gamma.Offset}")),
        pq: static pq => string.Create(CultureInfo.InvariantCulture, $"{PqForm}:{pq.Range.WhiteLuminance}:{pq.Range.MaxLuminance}"),
        hlg: static hlg => string.Create(CultureInfo.InvariantCulture, $"{HlgForm}:{hlg.Range.WhiteLuminance}:{hlg.Range.MaxLuminance}"),
        acesCc: static _ => "acescc",
        log: static log => log.Key);

    public static Fin<Transfer> Read(string value) =>
        s_named.TryGetValue(value, out Transfer? named) ? named
            : value.Split(':') switch {
                [GammaForm, .. { Length: 1 or 2 } levels] => toSeq(levels).Traverse(Number<float>).As().Bind(static read => Gamma.Of(read[0], read.Tail.Head.IfNone(0f))).Map(static Transfer (gamma) => gamma),
                [PqForm, .. { Length: 1 or 2 } levels] => from range in Display(levels) from pq in Pq.Of(range) select (Transfer)pq,
                [HlgForm, .. { Length: 1 or 2 } levels] => from range in Display(levels) from hlg in Hlg.Of(range) select (Transfer)hlg,
                _ => Fault.Of(ImagingReason.Missing, value),
            };

    public static Fault<ImagingReason>? Validate(string? value, IFormatProvider? provider, out Transfer? item) => Fault.Validate(value, Read, ImagingReason.Malformed, out item);

    protected virtual bool PrintMembers(StringBuilder builder) => builder.Append(ToValue()).Length > 0;

    private static Fin<DynamicRange> Display(string[] levels) =>
        toSeq(levels).Traverse(Number<double>).As().Map(static read => new DynamicRange(read[0], read.Tail.Head.IfNone(DynamicRange.High.MaxLuminance), DynamicRange.High.MinLuminance));

    private static Fin<DynamicRange> Displayed(DynamicRange range) =>
        Fault.Unless(
                double.IsNormal(range.WhiteLuminance) && double.IsNormal(range.MaxLuminance) && range.WhiteLuminance > 0d && range.MaxLuminance > 0d,
                ImagingReason.Range, (range.WhiteLuminance, range.MaxLuminance))
            .Map(_ => range);

    private static Fin<T> Number<T>(string text) where T : INumberBase<T> =>
        T.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out T? number) ? number : Fault.Of(ImagingReason.Malformed, text);

    // --- [CASES]

    public sealed record Linear : Transfer {
        public override ColorTransform Encode => ColorTransform.Of([]);
    }

    public sealed record Gamma : Transfer {
        internal Gamma(float exponent, float offset = 0f, Option<string> key = default) => (Exponent, Offset, Key) = (exponent, offset, key);

        public static Gamma Srgb { get; } = new(2.4f, 0.055f, "srgb");
        public static Gamma Rec1886 { get; } = new(2.4f);
        internal static Gamma Rec709 { get; } = new(1f / 0.45f, 0.099f, "rec709");

        public float Exponent { get; }
        public float Offset { get; }
        internal Option<string> Key { get; }
        public override ColorTransform Encode => new ColorTransform.Exponent(Offset > 0f ? ExponentStyle.MonCurveRev : ExponentStyle.BasicRev, new(Exponent), new(Offset));

        public static Fin<Gamma> Of(float exponent, float offset = 0f) =>
            Fault.Unless(
                    float.IsFinite(exponent) && float.IsFinite(offset) && exponent > 0f && offset >= 0f
                    && (offset is 0f || (exponent > 1f && ExponentStyle.Joint(new(exponent), new(offset)) is var (knee, slope) && float.IsFinite(knee.X) && float.IsFinite(slope.X))),
                    ImagingReason.Range, (exponent, offset))
                .Map(_ => Seq(Srgb, Rec709).Find(known => (known.Exponent, known.Offset) == (exponent, offset)).IfNone(() => new Gamma(exponent, offset)));
    }

    public sealed record Pq : Transfer {
        private Pq(DynamicRange range) => Luminance = (range.WhiteLuminance, range.MaxLuminance);

        public static Pq High { get; } = new(DynamicRange.High);

        public static Fin<Pq> Of(DynamicRange range) => Displayed(range).Map(static displayed => new Pq(displayed));
    }

    public sealed record Hlg : Transfer {
        private Hlg(DynamicRange range) => Luminance = (range.WhiteLuminance, range.MaxLuminance);

        public static Hlg High { get; } = new(DynamicRange.High);

        public static Fin<Hlg> Of(DynamicRange range) => Displayed(range).Map(static displayed => new Hlg(displayed));
    }

    public sealed record AcesCc : Transfer;

    public sealed record Log : Transfer {
        private Log(string key, LogCurve curve, Option<LowerSegment> lower = default) => (Key, Curve, Lower) = (key, curve, lower);

        internal static Log Log100 { get; } = new("log100", new(10f, new(0.5f), Vector3.One, Vector3.One, Vector3.Zero));
        internal static Log Log100Sqrt { get; } = new("log100-sqrt", new(10f, new(0.4f), Vector3.One, Vector3.One, Vector3.Zero));

        internal static Seq<Log> Known { get; } = [
            Log100, Log100Sqrt,
            new("acescct", LogCurve.Of(2f, new(1f / 17.52f), new(9.72f / 17.52f), Vector3.One, Vector3.Zero, new(1f / 128f))),
            new("arri-logc3", LogCurve.Of(10f, new(0.247189638318671f), new(0.385536998692443f), new(5.55555555555556f), new(0.0522722750251688f), new(0.0105909904954696f))),
            new("arri-logc4", LogCurve.Of(2f, new(0.0647954196341293f), new(-0.295908392682586f), new(2231.82630906769f), new(64f), new(-0.0180569961199113f))),
            new("sony-slog2", LogCurve.Of(10f, new(0.432699f * 876f / 1023f), new((0.646596f * 876f / 1023f) + (64f / 1023f)), new(155f / (219f * 0.9f)), new(0.037584f), Vector3.Zero)),
            new("sony-slog3", LogCurve.Of(10f, new(261.5f / 1023f), new(420f / 1023f), new(1f / 0.19f), new(0.01f / 0.19f), new(0.01125f), new Vector3((171.2102946929f - 95f) / 0.01125f / 1023f))),
            new("canon-log2", new(10f, new(0.24136077f), new(0.092864125f), new(87.099375f / 0.9f), Vector3.One),
                new LowerSegment.Logarithmic(0f, new LogCurve(10f, new(-0.24136077f), new(0.092864125f), new(-87.099375f / 0.9f), Vector3.One))),
            new("canon-log3", LogCurve.Of(10f, new(0.36726845f), new(0.12240537f), new(14.98325f / 0.9f), Vector3.One, new(0.014f * 0.9f), new Vector3(1.9754798f / 0.9f)),
                new LowerSegment.Logarithmic(-0.014f * 0.9f, new LogCurve(10f, new(-0.36726845f), new(0.12783901f), new(-14.98325f / 0.9f), Vector3.One))),
            new("red-log3g10", LogCurve.Of(10f, new(0.224282f), Vector3.Zero, new(155.975327f), new((0.01f * 155.975327f) + 1f), new(-0.01f))),
            new("panasonic-vlog", LogCurve.Of(10f, new(0.241514f), new(0.598206f), Vector3.One, new(0.00873f), new(0.01f))),
            new("fujifilm-flog", LogCurve.Of(10f, new(0.344676f), new(0.790453f), new(0.555556f), new(0.009468f), new(0.00089f), new Vector3(8.735631f))),
            new("fujifilm-flog2", LogCurve.Of(10f, new(0.245281f), new(0.384316f), new(5.555556f), new(0.064829f), new(0.000889f), new Vector3(8.799461f))),
            new("dji-dlog", LogCurve.Of(10f, new(0.256662970719888f), new(0.58455504907396f), new(0.9892f), new(0.0108f), new(0.00758078675f))),
            new("gopro-protune", new(113f, Vector3.One, Vector3.Zero, new(112f), Vector3.One)),
            new("nikon-nlog", new(float.E, new(150f / 1023f), new(619f / 1023f), Vector3.One, Vector3.Zero), new LowerSegment.Power(0.328f, 650f / 1023f, 0.0075f, 1f / 3f)),
            new("apple-log", new(2f, new(0.08550479f), new(0.69336945f), Vector3.One, new(0.00964052f)), new LowerSegment.Power(0.01f, 47.28711236f, 0.05641088f, 2f)),
            new("blackmagic-film-gen5", LogCurve.Of(float.E, new(0.0869287606549122f), new(0.530013339229194f), Vector3.One, new(0.00549407243225781f), new(0.005f))),
            new("davinci-intermediate", LogCurve.Of(2f, new(0.07329248f), new(0.07329248f * 7f), Vector3.One, new(0.0075f), new(0.00262409f), new Vector3(10.44426855f))),
            ((1f - 0.075f) / (16f * (0.7107f + (1.2359f * float.Log(128f * 16f))))) switch {
                var offset => ((1f - 0.075f) / float.Log(1f + (128f / offset))) switch {
                    var slope => new Log("filmlight-tlog", LogCurve.Of(float.E, new(slope), new(1f - (slope * float.Log(128f + offset))), Vector3.One, new(offset), Vector3.Zero)),
                },
            },
        ];

        internal string Key { get; }
        public LogCurve Curve { get; }
        public Option<LowerSegment> Lower { get; }
        public override ColorTransform Encode => Lower.IsNone ? new ColorTransform.Log(Curve) : base.Encode;
    }
}

public sealed record ColorEncoding(Gamut Gamut, Transfer Transfer) {

    // --- [CICP]

    private static readonly Seq<(CicpTransferCharacteristics Code, Transfer Function)> s_characteristics = [
        (CicpTransferCharacteristics.Linear, new Transfer.Linear()),
        (CicpTransferCharacteristics.Iec61966_2_1, Transfer.Gamma.Srgb),
        (CicpTransferCharacteristics.ItuRBt709_6, Transfer.Gamma.Rec709),
        (CicpTransferCharacteristics.ItuRBt601_7, Transfer.Gamma.Rec709),
        (CicpTransferCharacteristics.ItuRBt2020_2_10bit, Transfer.Gamma.Rec709),
        (CicpTransferCharacteristics.ItuRBt2020_2_12bit, Transfer.Gamma.Rec709),
        (CicpTransferCharacteristics.Iec61966_2_4, Transfer.Gamma.Rec709),
        (CicpTransferCharacteristics.ItuRBt1361_0, Transfer.Gamma.Rec709),
        (CicpTransferCharacteristics.SmpteSt240, new Transfer.Gamma(1f / 0.45f, 0.1115f)),
        (CicpTransferCharacteristics.Gamma2_2, new Transfer.Gamma(2.2f)),
        (CicpTransferCharacteristics.Gamma2_8, new Transfer.Gamma(2.8f)),
        (CicpTransferCharacteristics.Log100, Transfer.Log.Log100),
        (CicpTransferCharacteristics.Log100Sqrt, Transfer.Log.Log100Sqrt),
        (CicpTransferCharacteristics.SmpteSt2084, Transfer.Pq.High),
        (CicpTransferCharacteristics.AribStdB67, Transfer.Hlg.High),
    ];

    internal Option<CicpProfile> Cicp =>
        (Gamut.Cicp, s_characteristics.Find(row => (row.Function, Transfer) is (Transfer.Pq, Transfer.Pq) or (Transfer.Hlg, Transfer.Hlg) || row.Function == Transfer).Map(static row => row.Code))
            .Apply(static (primaries, transfer) => new CicpProfile {
                ColorPrimaries = primaries, TransferCharacteristics = transfer, MatrixCoefficients = CicpMatrixCoefficients.Identity, FullRange = true,
            }).As();

    public static Fin<ColorEncoding> Of(CicpProfile cicp) =>
        (Fault.Unless(cicp is { MatrixCoefficients: CicpMatrixCoefficients.Identity, FullRange: true }, ImagingReason.Unsupported, (cicp.MatrixCoefficients, cicp.FullRange)),
         Gamut.Known.Find(gamut => gamut.Cicp == Some(cicp.ColorPrimaries)).ToFin(Fault.Of(ImagingReason.Missing, cicp.ColorPrimaries)),
         s_characteristics.Find(row => row.Code == cicp.TransferCharacteristics).ToFin(Fault.Of(ImagingReason.Missing, cicp.TransferCharacteristics)))
            .Apply(static (_, gamut, row) => new ColorEncoding(gamut, row.Function)).As();

    // --- [TRANSFORMS]

    public ColorTransform To(ColorEncoding target) =>
        (float)(Transfer.Range.WhiteLuminance / target.Transfer.Range.WhiteLuminance) switch {
            _ when this == target => ColorTransform.Of([]),
            1f when Gamut == target.Gamut => ColorTransform.Of([Transfer.Decode, target.Transfer.Encode]),
            var scale => ColorTransform.Of([Transfer.Decode, new ColorTransform.Affine(Gamut.MatrixTo(target.Gamut) * Matrix4x4.CreateScale(scale)), target.Transfer.Encode]),
        };

    // --- [ICC]

    private static readonly Configuration s_pcs = new(xyzConfig: new XyzConfiguration(new WhitePoint(KnownIlluminants.D50Icc.X, KnownIlluminants.D50Icc.Y, KnownIlluminants.D50Icc.Z)));

    public Option<IccProfile> Icc(Option<DateTimeOffset> created = default) =>
        Transfer.Switch(
            linear: static _ => Some((Function: 0u, Parameters: Seq(1f))),
            gamma: static gamma => gamma.Offset is 0f
                ? Some((Function: 0u, Parameters: Seq(gamma.Exponent)))
                : ExponentStyle.Joint(new Vector3(gamma.Exponent), new Vector3(gamma.Offset)) switch {
                    var (knee, slope) => Some((Function: 3u, Parameters: Seq(gamma.Exponent, 1f / (1f + gamma.Offset), gamma.Offset / (1f + gamma.Offset), slope.X, knee.X))),
                },
            pq: static _ => None,
            hlg: static _ => None,
            acesCc: static _ => None,
            log: static _ => None)
        .Bind(curve => Profile(curve.Function, curve.Parameters, created.Map(static at => at.UtcDateTime)));

    private Option<IccProfile> Profile(uint function, Seq<float> parameters, Option<DateTime> created) {
        static Option<uint> S15Fixed16(float value) =>
            double.IsFinite(value) && double.Round(value * 65536d, MidpointRounding.ToEven) is >= int.MinValue and <= int.MaxValue and var scaled
                ? Some(unchecked((uint)(int)scaled))
                : None;
        static Option<Seq<uint>> XyzNumber(Vector3 xyz) => Seq(xyz.X, xyz.Y, xyz.Z).Traverse(static component => S15Fixed16(component)).As();
        static byte[] BigEndian(Seq<uint> words) {
            uint[] ordered = [.. words];
            if (BitConverter.IsLittleEndian)
                BinaryPrimitives.ReverseEndianness(ordered, ordered);
            return MemoryMarshal.AsBytes(ordered.AsSpan()).ToArray();
        }
        static byte[] Element(IccTypeSignature type, Seq<uint> words) => BigEndian([(uint)type, 0, .. words]);
        static byte[] MultiLocalizedUnicode(string text) => [
            .. Element(IccTypeSignature.MultiLocalizedUnicode, [1, 12, BinaryPrimitives.ReadUInt32BigEndian("enUS"u8), (uint)(sizeof(char) * text.Length), 28]), .. Encoding.BigEndianUnicode.GetBytes(text),
        ];

        Matrix4x4 colorants = Gamut.Columns(Gamut.Configuration, ColourSpace.RgbLinear, s_pcs, ColourSpace.Xyz);
        Matrix4x4 adaptation = Matrix4x4.Transpose(Gamut.Columns(new Configuration(xyzConfig: new XyzConfiguration(Gamut.Configuration.Rgb.WhitePoint)), ColourSpace.Xyz, s_pcs, ColourSpace.Xyz));
        return (
                XyzNumber(new Vector3(KnownIlluminants.D50Icc.X, KnownIlluminants.D50Icc.Y, KnownIlluminants.D50Icc.Z)),
                Seq(adaptation.X.AsVector3(), adaptation.Y.AsVector3(), adaptation.Z.AsVector3()).Traverse(static row => XyzNumber(row)).As().Map(static rows => rows.Flatten()),
                XyzNumber(colorants.X.AsVector3()),
                XyzNumber(colorants.Y.AsVector3()),
                XyzNumber(colorants.Z.AsVector3()),
                parameters.Traverse(static parameter => S15Fixed16(parameter)).As())
            .Apply((illuminant, chad, red, green, blue, curve) => {
                Seq<(Seq<IccProfileTag> Tags, byte[] Data)> elements = [
                    ([IccProfileTag.ProfileDescription], MultiLocalizedUnicode(string.Join(' ', Gamut.Configuration.Rgb.Name, Transfer.ToValue()))),
                    ([IccProfileTag.Copyright], MultiLocalizedUnicode("No copyright")),
                    ([IccProfileTag.MediaWhitePoint], Element(IccTypeSignature.Xyz, illuminant)),
                    ([IccProfileTag.ChromaticAdaptation], Element(IccTypeSignature.S15Fixed16Array, chad)),
                    ([IccProfileTag.RedMatrixColumn], Element(IccTypeSignature.Xyz, red)),
                    ([IccProfileTag.GreenMatrixColumn], Element(IccTypeSignature.Xyz, green)),
                    ([IccProfileTag.BlueMatrixColumn], Element(IccTypeSignature.Xyz, blue)),
                    ([IccProfileTag.RedTrc, IccProfileTag.GreenTrc, IccProfileTag.BlueTrc], Element(IccTypeSignature.ParametricCurve, [function << 16, .. curve])),
                ];
                int count = elements.Bind(static element => element.Tags).Count;
                int start = 128 + (sizeof(uint) * (1 + (3 * count)));
                (Seq<uint> table, byte[] body) = elements.Fold(
                    (Table: Seq<uint>(), Body: (byte[])[]),
                    (layout, element) => (
                        layout.Table.Concat(element.Tags.Bind(tag => Seq((uint)tag, (uint)(start + layout.Body.Length), (uint)element.Data.Length))),
                        [.. layout.Body, .. element.Data, .. new byte[-element.Data.Length & 3]]));
                byte[] profile = [
                    .. BigEndian([
                        (uint)(start + body.Length), 0, 0x04400000, (uint)IccProfileClass.DisplayDevice, (uint)IccColorSpaceType.Rgb, (uint)IccColorSpaceType.CieXyz,
                        .. created.Match(
                            Some: static at => Seq((uint)((at.Year << 16) | at.Month), (uint)((at.Day << 16) | at.Hour), (uint)((at.Minute << 16) | at.Second)),
                            None: static () => Seq(0u, 0u, 0u)),
                        BinaryPrimitives.ReadUInt32BigEndian("acsp"u8),
                        .. new uint[6], (uint)IccRenderingIntent.Perceptual, .. illuminant, .. new uint[12], (uint)count, .. table,
                    ]),
                    .. body,
                ];
                IccProfileId id = IccProfile.CalculateHash(profile);
                BigEndian([id.Part1, id.Part2, id.Part3, id.Part4]).CopyTo(profile, 84);
                return new IccProfile(profile);
            }).As();
    }
}
