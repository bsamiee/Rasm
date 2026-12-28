using System.Buffers.Binary;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using Rasm.Imaging.Pixels;
using Rasm.Storage.Digests;
using SixLabors.ImageSharp.ColorProfiles;
using SixLabors.ImageSharp.Metadata.Profiles.Cicp;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using Wacton.Unicolour;
using Wacton.Unicolour.Icc;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ColorEncoding(Gamut Gamut, Transfer Transfer) {
    private static readonly Transfer s_linear = new Transfer.Linear();

    public static ColorEncoding Srgb { get; } = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

    public static ColorEncoding Linear(Gamut gamut) => new(gamut, s_linear);

    public XxHash128 AppendDigest(XxHash128 hash) => hash.Matrix(Gamut.ToXyz).Text(Transfer.ToValue());

    // --- [CICP]

    private static readonly Seq<(Transfer Function, Seq<CicpTransferCharacteristics> Codes)> s_characteristics = [
        (s_linear, [CicpTransferCharacteristics.Linear]),
        (Transfer.Gamma.Srgb, [CicpTransferCharacteristics.Iec61966_2_1]),
        (Transfer.Gamma.Rec709, [
            CicpTransferCharacteristics.ItuRBt709_6, CicpTransferCharacteristics.ItuRBt601_7, CicpTransferCharacteristics.ItuRBt2020_2_10bit,
            CicpTransferCharacteristics.ItuRBt2020_2_12bit, CicpTransferCharacteristics.Iec61966_2_4, CicpTransferCharacteristics.ItuRBt1361_0,
        ]),
        (new Transfer.Gamma(1f / 0.45f, 0.1115f), [CicpTransferCharacteristics.SmpteSt240]),
        (new Transfer.Gamma(2.2f), [CicpTransferCharacteristics.Gamma2_2]),
        (new Transfer.Gamma(2.8f), [CicpTransferCharacteristics.Gamma2_8]),
        (Transfer.Log.Log100, [CicpTransferCharacteristics.Log100]),
        (Transfer.Log.Log100Sqrt, [CicpTransferCharacteristics.Log100Sqrt]),
        (Transfer.Pq.High, [CicpTransferCharacteristics.SmpteSt2084]),
        (Transfer.Hlg.High, [CicpTransferCharacteristics.AribStdB67]),
    ];

    internal Option<CicpProfile> Cicp
        => (Gamut.Cicp,
            s_characteristics.Find(row => (row.Function, Transfer) is (Transfer.Pq, Transfer.Pq) or (Transfer.Hlg, Transfer.Hlg) || row.Function == Transfer).Map(static row => row.Codes[0]))
            .Apply(static (primaries, transfer) => new CicpProfile {
                ColorPrimaries = primaries, TransferCharacteristics = transfer, MatrixCoefficients = CicpMatrixCoefficients.Identity, FullRange = true,
            }).As();

    public static Fin<ColorEncoding> Of(CicpProfile cicp)
        => (Fault.Unless(cicp.MatrixCoefficients is CicpMatrixCoefficients.Identity, ImagingReason.Unsupported, cicp.MatrixCoefficients),
         Gamut.Known.Find(gamut => gamut.Cicp == Some(cicp.ColorPrimaries)).ToFin(Fault.Of(ImagingReason.Missing, cicp.ColorPrimaries)),
         s_characteristics.Find(row => row.Codes.Exists(code => code == cicp.TransferCharacteristics)).ToFin(Fault.Of(ImagingReason.Missing, cicp.TransferCharacteristics)))
            .Apply(static (_, gamut, row) => new ColorEncoding(gamut, row.Function)).As();

    // --- [TRANSFORMS]

    public ColorTransform Encode => Transfer.Transform(decode: false, Gamut);

    public ColorTransform Decode => Transfer.Transform(decode: true, Gamut);

    public ColorTransform To(ColorEncoding target)
        => this == target ? ColorTransform.Of([]) : RelativeWhite(target) switch {
            1f when Gamut == target.Gamut => ColorTransform.Of([Decode, target.Encode]),
            var scale => ColorTransform.Of([Decode, new ColorTransform.Affine(LinearTo(target, scale)), target.Encode]),
        };

    public Func<Vector4, Vector4> Transform(ColorEncoding target) {
        (Func<Vector3, Vector3> light, _) = Transfer.Response(Gamut);
        (_, Func<Vector3, Vector3> signal) = target.Transfer.Response(target.Gamut);
        Matrix4x4 linear = LinearTo(target, RelativeWhite(target));
        return sample => new(signal(Vector3.Transform(light(sample.AsVector3()), linear)), sample.W);
    }

    private float RelativeWhite(ColorEncoding target) => (float)(Transfer.Range.WhiteLuminance / target.Transfer.Range.WhiteLuminance);

    private Matrix4x4 LinearTo(ColorEncoding target, float scale) => Gamut.MatrixTo(target.Gamut) * Matrix4x4.CreateScale(scale);

    // --- [ICC]

    private static readonly Vector3 s_d50 = new(KnownIlluminants.D50Icc.X, KnownIlluminants.D50Icc.Y, KnownIlluminants.D50Icc.Z);
    private static readonly Configuration s_pcs = new(xyzConfig: new XyzConfiguration(new WhitePoint(s_d50.X, s_d50.Y, s_d50.Z)));
    private static readonly Func<Gamut, Matrix4x4> s_colorants = memo(static (Gamut gamut) => Gamut.Columns(gamut.Configuration, ColourSpace.RgbLinear, s_pcs, ColourSpace.Xyz));

    public static Option<ColorEncoding> Of(IccProfile profile)
        => from source in Try.lift(() => {
            byte[] data = profile.ToByteArray();
            BigEndian([0x0001_0001, 0x0001_0000, 0]).CopyTo(data, 24);
            return (profile.Header, Profile: new Profile(data));
        }).Run().ToOption()
           let device = new IccConfiguration(source.Profile, Intent.RelativeColorimetric)
           where source.Header.ProfileConnectionSpace is IccColorSpaceType.CieXyz && device.Error is null
               && !source.Profile.Tags.Exists(static tag => tag.Signature.StartsWith("A2B", StringComparison.Ordinal))
           from encoding in source.Header.DataColorSpace switch {
               IccColorSpaceType.Rgb =>
                   from columns in Seq("rXYZ", "gXYZ", "bXYZ").Traverse(signature => Numbers(source.Profile, signature, 3)).As()
                   let colorants = Matrix4x4.Transpose(Gamut.Homogeneous([.. columns.Flatten()], 3))
                   from transfer in Matched(device, 3, Vector3.Transform(Vector3.One, colorants))
                   from gamut in Gamut.Known.Find(known => Apart(s_colorants(known) - colorants) < 2e-3f) | Stated(source.Profile, colorants)
                   select new ColorEncoding(gamut, transfer),
               IccColorSpaceType.Gray => Matched(device, 1, s_d50).Map(static transfer => new ColorEncoding(Gamut.StandardRgb, transfer)),
               _ => None,
           }
           select encoding;

    private static float Apart(Matrix4x4 difference) => Vector4.Sum(Vector4.Abs(difference.X) + Vector4.Abs(difference.Y) + Vector4.Abs(difference.Z));

    private static Option<Transfer> Matched(IccConfiguration device, int channels, Vector3 white) {
        Configuration connected = new(xyzConfig: s_pcs.Xyz, iccConfig: device);
        Seq<(Vector3 Signal, Vector3 Light)> samples = toSeq(Range(0, 33)).Map(static step => step / 32f).Map(signal =>
            (new Vector3(signal), Gamut.Vector(new Unicolour(connected, new Channels([.. Enumerable.Repeat((double)signal, channels)])).Xyz) / white)).Strict();
        Option<Transfer> measured = samples[16].Light.Y is > 0f and < 1f and var middle
            ? Transfer.Gamma.Of(float.Round(-float.Log2(middle), 4, MidpointRounding.ToEven)).ToOption().Map(static Transfer (gamma) => gamma) : None;
        return (Seq(s_linear, Transfer.Gamma.Srgb, Transfer.Gamma.Rec709) + measured.ToSeq()).Find(candidate => samples.ForAll(sample =>
            Vector3.LessThanAll(Vector3.Abs(candidate.Response(Gamut.StandardRgb).Light(sample.Signal) - sample.Light), new Vector3(5e-4f))));
    }

    private static Option<Gamut> Stated(Profile source, Matrix4x4 colorants)
        => from adapted in Numbers(source, "chad", 9).Map(static held => Gamut.Homogeneous([.. held], 3))
               | Numbers(source, "wtpt", 3).Map(static white => Adapted(new WhitePoint(white[0], white[1], white[2])))
           from native in ColorTransform.Affine.Inverted(adapted).ToOption()
           from gamut in Gamut.Of(colorants * native, Vector3.Transform(s_d50, native)).ToOption()
           select gamut;

    private static Option<Seq<float>> Numbers(Profile source, string signature, int count)
        => Optional(source.Tags.Find(tag => string.Equals(tag.Signature, signature, StringComparison.Ordinal)))
            .Filter(tag => tag.Data.Length >= 2 * sizeof(uint) + sizeof(int) * count)
            .Map(tag => toSeq(Range(0, count)).Map(at => BinaryPrimitives.ReadInt32BigEndian(tag.Data.AsSpan(2 * sizeof(uint) + sizeof(int) * at)) / 65536f).Strict());

    private static Matrix4x4 Adapted(WhitePoint white) => Gamut.Columns(new Configuration(xyzConfig: new XyzConfiguration(white)), ColourSpace.Xyz, s_pcs, ColourSpace.Xyz);

    public Option<IccProfile> Icc(Option<DateTimeOffset> created = default)
        => Assembled(IccColorSpaceType.Rgb, [
            ([IccProfileTag.RedMatrixColumn], Fixed(IccTypeSignature.Xyz, s_colorants(Gamut).X.AsVector3())),
            ([IccProfileTag.GreenMatrixColumn], Fixed(IccTypeSignature.Xyz, s_colorants(Gamut).Y.AsVector3())),
            ([IccProfileTag.BlueMatrixColumn], Fixed(IccTypeSignature.Xyz, s_colorants(Gamut).Z.AsVector3())),
            ([IccProfileTag.RedTrc, IccProfileTag.GreenTrc, IccProfileTag.BlueTrc], Trc),
        ], created);

    internal Option<IccProfile> Gray(Option<DateTimeOffset> created) => Assembled(IccColorSpaceType.Gray, [([IccProfileTag.GrayTrc], Trc)], created);

    private Option<byte[]> Trc
        => Transfer switch {
            Transfer.Linear => Fixed(IccTypeSignature.ParametricCurve, [1f], 0u),
            Transfer.Gamma { Offset: 0f } gamma => Fixed(IccTypeSignature.ParametricCurve, [gamma.Exponent], 0u),
            Transfer.Gamma { Curve: var curve } gamma => Fixed(IccTypeSignature.ParametricCurve, [gamma.Exponent, curve.Scale, curve.Shift, curve.Slope, curve.Joint], 3u << 16),
            Transfer.Pq or Transfer.Hlg or Transfer.AcesCc or Transfer.Log => None,
        };

    private Option<IccProfile> Assembled(IccColorSpaceType space, Seq<(Seq<IccProfileTag> Tags, Option<byte[]> Data)> channels, Option<DateTimeOffset> created) {
        Matrix4x4 adaptation = Matrix4x4.Transpose(Adapted(Gamut.Configuration.Rgb.WhitePoint));
        return
            from white in Fixed(IccTypeSignature.Xyz, s_d50)
            from elements in (Seq<(Seq<IccProfileTag> Tags, Option<byte[]> Data)>(
                    ([IccProfileTag.ProfileDescription], MultiLocalizedUnicode(string.Join(' ', Gamut.Configuration.Rgb.Name, Transfer.ToValue()))),
                    ([IccProfileTag.Copyright], MultiLocalizedUnicode("No copyright")),
                    ([IccProfileTag.MediaWhitePoint], white),
                    ([IccProfileTag.ChromaticAdaptation], Fixed(IccTypeSignature.S15Fixed16Array, adaptation.X.AsVector3(), adaptation.Y.AsVector3(), adaptation.Z.AsVector3()))) + channels)
                .Traverse(static element => element.Data.Map(data => (element.Tags, Data: data))).As()
            let count = elements.Bind(static element => element.Tags).Count
            let offsets = elements.Scan(128 + sizeof(uint) * (1 + 3 * count), static (at, element) => at + ((element.Data.Length + 3) & ~3)).Strict()
            select Identified([
                .. BigEndian([
                    (uint)offsets[elements.Count], 0, 0x04400000, (uint)IccProfileClass.DisplayDevice, (uint)space, (uint)IccColorSpaceType.CieXyz,
                    .. created.Map(static held => held.UtcDateTime).Map(static at =>
                        Seq((uint)((at.Year << 16) | at.Month), (uint)((at.Day << 16) | at.Hour), (uint)((at.Minute << 16) | at.Second))).IfNone(Seq(0u, 0u, 0u)),
                    BinaryPrimitives.ReadUInt32BigEndian("acsp"u8), .. new uint[6], (uint)IccRenderingIntent.Perceptual,
                ]),
                .. white[(2 * sizeof(uint))..],
                .. BigEndian([
                    .. new uint[12], (uint)count,
                    .. elements.Zip(offsets, static (element, at) => element.Tags.Bind(tag => Seq((uint)tag, (uint)at, (uint)element.Data.Length))).Flatten(),
                ]),
                .. elements.Bind(static element => toSeq(element.Data.Concat(new byte[-element.Data.Length & 3]))),
            ]);
    }

    private static IccProfile Identified(byte[] profile) {
        IccProfileId id = IccProfile.CalculateHash(profile);
        BigEndian([id.Part1, id.Part2, id.Part3, id.Part4]).CopyTo(profile, 84);
        return new IccProfile(profile);
    }

    private static Option<byte[]> Fixed(IccTypeSignature type, params ReadOnlySpan<Vector3> values) => Fixed(type, toSeq(MemoryMarshal.Cast<Vector3, float>(values).ToArray()));

    private static Option<byte[]> Fixed(IccTypeSignature type, Seq<float> values, params ReadOnlySpan<uint> lead) {
        uint[] opening = [(uint)type, 0, .. lead];
        return values.Traverse(static value =>
            double.IsFinite(value) && double.Round(value * 65536d, MidpointRounding.ToEven) is >= int.MinValue and <= int.MaxValue and var scaled ? Some(unchecked((uint)(int)scaled)) : None)
            .As().Map(words => BigEndian([.. opening, .. words]));
    }

    private static byte[] MultiLocalizedUnicode(string text)
        => [
        .. BigEndian([(uint)IccTypeSignature.MultiLocalizedUnicode, 0, 1, 12, BinaryPrimitives.ReadUInt32BigEndian("enUS"u8), (uint)(sizeof(char) * text.Length), 28]),
        .. Encoding.BigEndianUnicode.GetBytes(text),
    ];

    internal static byte[] BigEndian(ReadOnlySpan<uint> words) {
        byte[] encoded = new byte[sizeof(uint) * words.Length];
        BinaryPrimitives.ReverseEndianness(words, MemoryMarshal.Cast<byte, uint>(encoded.AsSpan()));
        return encoded;
    }
}

public sealed record ColorMetadata {
    private ColorMetadata(PixelContent content, float edrHeadroom = 1f,
        Option<float> contentAverageLightLevel = default, Option<float> masteringPeakNits = default)
        => (Content, EdrHeadroom, ContentAverageLightLevel, MasteringPeakNits) = (content, edrHeadroom, contentAverageLightLevel, masteringPeakNits);

    public PixelContent Content { get; }
    public ColorEncoding Encoding => Content.Encoding.IfNone(static () => ColorEncoding.Linear(Gamut.StandardRgb));
    public float EdrHeadroom { get; }
    public Option<float> ContentAverageLightLevel { get; }
    public Option<float> MasteringPeakNits { get; }

    public static ColorMetadata LinearSrgb { get; } = Linear(Gamut.StandardRgb);
    public static ColorMetadata Srgb { get; } = Display(Gamut.StandardRgb);
    public static ColorMetadata LinearDisplayP3 { get; } = Linear(Gamut.DisplayP3);
    public static ColorMetadata DisplayP3 { get; } = Display(Gamut.DisplayP3);
    public static ColorMetadata LinearRec2020 { get; } = Linear(Gamut.Rec2020);
    public static ColorMetadata Acescg { get; } = Linear(Gamut.Acescg);
    public static ColorMetadata HdrPq { get; } = High(Transfer.Pq.High);
    public static ColorMetadata HdrHlg { get; } = High(Transfer.Hlg.High);
    public static ColorMetadata Data { get; } = new(new PixelContent.Values());

    private static ColorMetadata Linear(Gamut gamut) => new(new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Linear(gamut)));

    private static ColorMetadata Display(Gamut gamut) => new(new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Srgb with { Gamut = gamut }));

    private static ColorMetadata High(Transfer transfer)
        => new(new PixelContent.Colors(AlphaConvention.Associated, new ColorEncoding(Gamut.Rec2020, transfer)),
            edrHeadroom: (float)(transfer.Range.MaxLuminance / transfer.Range.WhiteLuminance),
            masteringPeakNits: Some((float)transfer.Range.MaxLuminance));

    public static Fin<ColorMetadata> Validated(
        PixelContent content,
        float edrHeadroom = 1f,
        Option<float> contentAverageLightLevel = default,
        Option<float> masteringPeakNits = default)
        => Fault.Unless(
                edrHeadroom is >= 1f and < float.PositiveInfinity
                && contentAverageLightLevel.ForAll(static value => value is >= 0f and < float.PositiveInfinity)
                && masteringPeakNits.ForAll(static value => value is > 0f and < float.PositiveInfinity),
                ImagingReason.Range, (edrHeadroom, contentAverageLightLevel, masteringPeakNits))
            .Map(_ => new ColorMetadata(content, edrHeadroom, contentAverageLightLevel, masteringPeakNits));

    public static ColorMetadata FromContent(PixelContent content) => content is PixelContent.Values ? Data : new(content);

    public XxHash128 AppendDigest(XxHash128 hash)
        => hash.Optional(Content is PixelContent.Colors colors ? Some(colors) : None, static (digest, color) =>
                digest.Text(color.Alpha.Key).Optional(color.Stated, static (current, encoding) => encoding.AppendDigest(current)))
            .Single(EdrHeadroom)
            .Optional(ContentAverageLightLevel, static (h, v) => h.Single(v))
            .Optional(MasteringPeakNits, static (h, v) => h.Single(v));
}
