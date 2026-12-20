using System.Buffers.Binary;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp.ColorProfiles;
using SixLabors.ImageSharp.Metadata.Profiles.Cicp;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorEncoding(Gamut Gamut, Transfer Transfer) {
    private static readonly Transfer s_linear = new Transfer.Linear();

    public static ColorEncoding Srgb { get; } = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

    public static ColorEncoding Linear(Gamut gamut) => new(gamut, s_linear);

    public void AppendDigest(XxHash128 hash) => hash.Matrix(Gamut.ToXyz).Text(Transfer.ToValue());

    // --- [CICP]

    private static readonly Seq<(CicpTransferCharacteristics Code, Transfer Function)> s_characteristics = [
        (CicpTransferCharacteristics.Linear, s_linear),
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

    internal Option<CicpProfile> Cicp
        => (Gamut.Cicp, s_characteristics.Find(row => (row.Function, Transfer) is (Transfer.Pq, Transfer.Pq) or (Transfer.Hlg, Transfer.Hlg) || row.Function == Transfer).Map(static row => row.Code))
            .Apply(static (primaries, transfer) => new CicpProfile {
                ColorPrimaries = primaries, TransferCharacteristics = transfer, MatrixCoefficients = CicpMatrixCoefficients.Identity, FullRange = true,
            }).As();

    public static Fin<ColorEncoding> Of(CicpProfile cicp)
        => (Fault.Unless(cicp.MatrixCoefficients is CicpMatrixCoefficients.Identity, ImagingReason.Unsupported, cicp.MatrixCoefficients),
         Gamut.Known.Find(gamut => gamut.Cicp == Some(cicp.ColorPrimaries)).ToFin(Fault.Of(ImagingReason.Missing, cicp.ColorPrimaries)),
         s_characteristics.Find(row => row.Code == cicp.TransferCharacteristics).ToFin(Fault.Of(ImagingReason.Missing, cicp.TransferCharacteristics)))
            .Apply(static (_, gamut, row) => new ColorEncoding(gamut, row.Function)).As();

    // --- [TRANSFORMS]

    public ColorTransform To(ColorEncoding target)
        => this == target ? ColorTransform.Of([]) : RelativeWhite(target) switch {
            1f when Gamut == target.Gamut => ColorTransform.Of([Transfer.Decode, target.Transfer.Encode]),
            var scale => ColorTransform.Of([Transfer.Decode, new ColorTransform.Affine(LinearTo(target, scale)), target.Transfer.Encode]),
        };

    internal Fin<Func<Vector4, Vector4>> Transform(ColorEncoding target) {
        if (this == target)
            return Fin.Succ<Func<Vector4, Vector4>>(identity);

        (Func<float, float> light, _) = Transfer.Response;
        (_, Func<float, float> signal) = target.Transfer.Response;
        Matrix4x4 linear = LinearTo(target, RelativeWhite(target));
        return Fin.Succ<Func<Vector4, Vector4>>(Convert);

        Vector4 Convert(Vector4 sample) {
            Vector3 color = Vector3.Transform(new(light(sample.X), light(sample.Y), light(sample.Z)), linear);
            return new(signal(color.X), signal(color.Y), signal(color.Z), sample.W);
        }
    }

    private float RelativeWhite(ColorEncoding target) => (float)(Transfer.Range.WhiteLuminance / target.Transfer.Range.WhiteLuminance);

    private Matrix4x4 LinearTo(ColorEncoding target, float scale) => Gamut.MatrixTo(target.Gamut) * Matrix4x4.CreateScale(scale);

    // --- [ICC]

    private static readonly Vector3 s_d50 = new(KnownIlluminants.D50Icc.X, KnownIlluminants.D50Icc.Y, KnownIlluminants.D50Icc.Z);
    private static readonly Configuration s_pcs = new(xyzConfig: new XyzConfiguration(new WhitePoint(s_d50.X, s_d50.Y, s_d50.Z)));
    private static readonly Func<Gamut, Matrix4x4> s_colorants = memo(static (Gamut gamut) => Gamut.Columns(gamut.Configuration, ColourSpace.RgbLinear, s_pcs, ColourSpace.Xyz));

    public static Option<ColorEncoding> Of(IccProfile profile)
        => Try.lift(() => (Data: profile.ToByteArray(), profile.Header)).Run().ToOption()
            .Filter(static source => source.Header.ProfileConnectionSpace is IccColorSpaceType.CieXyz)
            .Bind(source => IccTags.Of(source.Data)
                .Bind(tags => source.Header.DataColorSpace switch {
                    IccColorSpaceType.Rgb =>
                        from gamut in Primaries(tags)
                        from transfer in tags.Matched([IccProfileTag.RedTrc, IccProfileTag.GreenTrc, IccProfileTag.BlueTrc])
                        select new ColorEncoding(gamut, transfer),
                    IccColorSpaceType.Gray => tags.Matched([IccProfileTag.GrayTrc]).Map(static transfer => new ColorEncoding(Gamut.StandardRgb, transfer)),
                    _ => None,
                }));

    public Option<IccProfile> Icc(Option<DateTimeOffset> created = default)
        => from curve in Trc
           let columns = s_colorants(Gamut)
           from red in Xyz(columns.X.AsVector3())
           from green in Xyz(columns.Y.AsVector3())
           from blue in Xyz(columns.Z.AsVector3())
           from profile in Profile(IccColorSpaceType.Rgb, [
               ([IccProfileTag.RedMatrixColumn], red), ([IccProfileTag.GreenMatrixColumn], green), ([IccProfileTag.BlueMatrixColumn], blue),
               ([IccProfileTag.RedTrc, IccProfileTag.GreenTrc, IccProfileTag.BlueTrc], curve),
           ], created)
           select profile;

    internal Option<IccProfile> Gray(Option<DateTimeOffset> created) => Trc.Bind(curve => Profile(IccColorSpaceType.Gray, [([IccProfileTag.GrayTrc], curve)], created));

    private Option<byte[]> Trc
        => IccCurve.Of(Transfer).Bind(static curve => (curve.Offset is 0f ? Seq(curve.Gamma) : Seq(curve.Gamma, curve.Scale, curve.Offset, curve.Slope, curve.Joint)).Traverse(static value => S15Fixed16(value)).As()
            .Map(words => Element(IccTypeSignature.ParametricCurve, [curve.Offset is 0f ? 0u : 3u << 16, .. words])));

    private static Option<Gamut> Primaries(IccTags tags)
        => from red in tags.Xyz(IccProfileTag.RedMatrixColumn)
           from green in tags.Xyz(IccProfileTag.GreenMatrixColumn)
           from blue in tags.Xyz(IccProfileTag.BlueMatrixColumn)
           let nearest = Gamut.Known.AsEnumerable().Select(known => (Gamut: known, Columns: s_colorants(known)))
               .Select(known => (known.Gamut, Distance: Apart(known.Columns.X, red) + Apart(known.Columns.Y, green) + Apart(known.Columns.Z, blue)))
               .MinBy(static known => known.Distance)
           from gamut in nearest.Distance < 2e-3f ? Some(nearest.Gamut) : Stated(tags, red, green, blue)
           select gamut;

    private static Option<Gamut> Stated(IccTags tags, Vector3 red, Vector3 green, Vector3 blue)
        => from adapted in tags.Matrix(IccProfileTag.ChromaticAdaptation) | tags.Xyz(IccProfileTag.MediaWhitePoint).Map(static white => Adapted(new WhitePoint(white.X, white.Y, white.Z)))
           from native in ColorTransform.Affine.Inverted(adapted).ToOption()
           let white = Vector3.Transform(s_d50, native)
           from gamut in Gamut.Of(
               Chroma(Vector3.Transform(red, native)), Chroma(Vector3.Transform(green, native)), Chroma(Vector3.Transform(blue, native)),
               new WhitePoint(white.X, white.Y, white.Z)).ToOption()
           select gamut;

    private static Chromaticity Chroma(Vector3 xyz) => new WhitePoint(xyz.X, xyz.Y, xyz.Z).Chromaticity;

    private static float Apart(Vector4 known, Vector3 stated) => Vector3.Sum(Vector3.Abs(known.AsVector3() - stated));

    private static Matrix4x4 Adapted(WhitePoint white) => Gamut.Columns(new Configuration(xyzConfig: new XyzConfiguration(white)), ColourSpace.Xyz, s_pcs, ColourSpace.Xyz);

    private Option<IccProfile> Profile(IccColorSpaceType space, Seq<(Seq<IccProfileTag> Tags, byte[] Data)> channels, Option<DateTimeOffset> created) {
        Matrix4x4 adaptation = Matrix4x4.Transpose(Adapted(Gamut.Configuration.Rgb.WhitePoint));
        return from chad in Seq(adaptation.X, adaptation.Y, adaptation.Z).Bind(static row => Seq(row.X, row.Y, row.Z)).Traverse(static value => S15Fixed16(value)).As()
               from illuminant in Seq(s_d50.X, s_d50.Y, s_d50.Z).Traverse(static value => S15Fixed16(value)).As()
               let elements = Seq<(Seq<IccProfileTag> Tags, byte[] Data)>(
                   ([IccProfileTag.ProfileDescription], MultiLocalizedUnicode(string.Join(' ', Gamut.Configuration.Rgb.Name, Transfer.ToValue()))),
                   ([IccProfileTag.Copyright], MultiLocalizedUnicode("No copyright")),
                   ([IccProfileTag.MediaWhitePoint], Element(IccTypeSignature.Xyz, illuminant)),
                   ([IccProfileTag.ChromaticAdaptation], Element(IccTypeSignature.S15Fixed16Array, chad))) + channels
               let count = elements.Bind(static element => element.Tags).Count
               let start = 128 + sizeof(uint) * (1 + 3 * count)
               let offsets = elements.Scan(start, static (at, element) => at + ((element.Data.Length + 3) & ~3)).Strict()
               let table = elements.Zip(offsets, static (element, at) => element.Tags.Bind(tag => Seq((uint)tag, (uint)at, (uint)element.Data.Length)))
               select Identified([
                   .. BigEndian([
                       (uint)offsets[elements.Count], 0, 0x04400000, (uint)IccProfileClass.DisplayDevice, (uint)space, (uint)IccColorSpaceType.CieXyz,
                       .. created.Map(static held => held.UtcDateTime).Map(static at => Seq((uint)((at.Year << 16) | at.Month), (uint)((at.Day << 16) | at.Hour), (uint)((at.Minute << 16) | at.Second))).IfNone(Seq(0u, 0u, 0u)),
                       BinaryPrimitives.ReadUInt32BigEndian("acsp"u8),
                       .. new uint[6], (uint)IccRenderingIntent.Perceptual, .. illuminant, .. new uint[12], (uint)count, .. table.SelectMany(static row => row),
                   ]),
                   .. elements.AsEnumerable().SelectMany(static element => element.Data.Concat(new byte[-element.Data.Length & 3])),
               ]);
    }

    private static IccProfile Identified(byte[] profile) {
        IccProfileId id = IccProfile.CalculateHash(profile);
        BigEndian([id.Part1, id.Part2, id.Part3, id.Part4]).CopyTo(profile, 84);
        return new IccProfile(profile);
    }

    private static Option<uint> S15Fixed16(float value)
        => double.IsFinite(value) && double.Round(value * 65536d, MidpointRounding.ToEven) is >= int.MinValue and <= int.MaxValue and var scaled ? Some(unchecked((uint)(int)scaled)) : None;

    private static Option<byte[]> Xyz(Vector3 value)
        => Seq(value.X, value.Y, value.Z).Traverse(static component => S15Fixed16(component)).As().Map(static words => Element(IccTypeSignature.Xyz, words));

    private static byte[] Element(IccTypeSignature type, Seq<uint> words) => BigEndian([(uint)type, 0, .. words]);

    private static byte[] MultiLocalizedUnicode(string text)
        => [
        .. Element(IccTypeSignature.MultiLocalizedUnicode, [1, 12, BinaryPrimitives.ReadUInt32BigEndian("enUS"u8), (uint)(sizeof(char) * text.Length), 28]), .. Encoding.BigEndianUnicode.GetBytes(text),
    ];

    private static byte[] BigEndian(ReadOnlySpan<uint> words) {
        byte[] encoded = MemoryMarshal.AsBytes(words).ToArray();
        Span<uint> native = BitConverter.IsLittleEndian ? MemoryMarshal.Cast<byte, uint>(encoded.AsSpan()) : [];
        BinaryPrimitives.ReverseEndianness(native, native);
        return encoded;
    }
}

internal sealed record IccCurve(float Gamma, float Scale = 1f, float Offset = 0f, float Slope = 0f, float Joint = 0f, float Lift = 0f, float Toe = 0f) {
    public float Light(float signal) => signal >= Joint ? float.Pow(float.Max(Scale * signal + Offset, 0f), Gamma) + Lift : Slope * signal + Toe;

    public float Signal(float light) => light >= Light(Joint) ? (float.Pow(light - Lift, 1f / Gamma) - Offset) / Scale : Slope is 0f ? 0f : (light - Toe) / Slope;

    public static Option<IccCurve> Of(Transfer transfer)
        => transfer switch {
            Transfer.Linear => Some(new IccCurve(1f)),
            Transfer.Gamma gamma => Some(Of(gamma)),
            Transfer.Pq or Transfer.Hlg or Transfer.AcesCc or Transfer.Log => None,
        };

    public static IccCurve Of(Transfer.Gamma gamma) {
        if (gamma.Offset is 0f)
            return new IccCurve(gamma.Exponent);

        (Vector3 knee, Vector3 slope) = ExponentStyle.Joint(new(gamma.Exponent), new(gamma.Offset));
        float scale = 1f + gamma.Offset;
        return new IccCurve(gamma.Exponent, 1f / scale, gamma.Offset / scale, slope.X, knee.X);
    }

    public static Option<IccCurve> Of(uint function, Seq<float> held)
        => function switch {
            0 => new IccCurve(held[0]),
            1 when held[1] is not 0f => new IccCurve(held[0], held[1], held[2], Joint: -held[2] / held[1]),
            2 when held[1] is not 0f => new IccCurve(held[0], held[1], held[2], Joint: -held[2] / held[1], Lift: held[3], Toe: held[3]),
            3 => new IccCurve(held[0], held[1], held[2], held[3], held[4]),
            4 => new IccCurve(held[0], held[1], held[2], held[3], held[4], held[5], held[6]),
            _ => Option<IccCurve>.None,
        };
}

internal sealed record IccTags(HashMap<IccProfileTag, ReadOnlyMemory<byte>> Elements) {
    private static readonly Seq<int> s_parameters = [1, 3, 4, 5, 7];
    private static readonly Seq<float> s_signals = toSeq(Range(0, 33)).Map(static step => step / 32f).Strict();

    public static Option<IccTags> Of(ReadOnlyMemory<byte> data)
        => from size in Word(data, 0).Filter(size => size >= 132 && size <= data.Length)
           from signature in Word(data, 36).Filter(static signature => signature == BinaryPrimitives.ReadUInt32BigEndian("acsp"u8))
           from count in Word(data, 128).Filter(count => count <= (size - 132) / 12)
           from rows in toSeq(Range(0, (int)count)).Map(static row => 132 + 12 * row).Traverse(at =>
               from tag in Word(data, at)
               from offset in Word(data, at + 4).Filter(offset => offset >= 132 + 12 * count && offset % 4 is 0)
               from length in Word(data, at + 8).Filter(static length => length >= 8)
               from element in Part(data[..(int)size], offset, length)
               select (Tag: (IccProfileTag)tag, Data: element)).As()
           where rows.Map(static row => row.Tag).Distinct().Count == count && rows.ForAll(static row => row.Tag is not (
               IccProfileTag.AToB0 or IccProfileTag.AToB1 or IccProfileTag.AToB2 or IccProfileTag.DToB0 or IccProfileTag.DToB1 or IccProfileTag.DToB2 or IccProfileTag.DToB3))
           select new IccTags(toHashMap(rows));

    public Option<Transfer> Matched(Seq<IccProfileTag> channels)
        => from entries in channels.Traverse(tag => Elements.Find(tag)).As()
           from curves in entries.Distinct().Traverse(static element => Curve(element)).As()
           let lights = curves.Map(curve => s_signals.Map(curve).Strict()).Strict()
           let measured = lights.Head.Bind(static held => held[s_signals.Count / 2] is > 0f and < 1f and var middle
               ? Transfer.Gamma.Of(float.Round(-float.Log2(middle), 4, MidpointRounding.ToEven)).ToOption().Map(static Transfer (gamma) => gamma)
               : None)
           from transfer in (Seq<Transfer>(new Transfer.Linear(), Transfer.Gamma.Srgb, Transfer.Gamma.Rec709) + measured.ToSeq()).Find(candidate =>
               IccCurve.Of(candidate).Exists(curve => s_signals.Map((signal, index) => (Light: curve.Light(signal), Index: index))
                   .ForAll(sample => lights.ForAll(channel => float.Abs(channel[sample.Index] - sample.Light) < 5e-4f))))
           select transfer;

    public Option<Vector3> Xyz(IccProfileTag tag) => Numbers(tag, IccTypeSignature.Xyz, 8, 3).Map(static held => new Vector3(held[0], held[1], held[2]));

    public Option<Matrix4x4> Matrix(IccProfileTag tag)
        => Numbers(tag, IccTypeSignature.S15Fixed16Array, 8, 9).Map(static held => new Matrix4x4(held[0], held[3], held[6], 0f, held[1], held[4], held[7], 0f, held[2], held[5], held[8], 0f, 0f, 0f, 0f, 1f));

    private static Option<Func<float, float>> Curve(ReadOnlyMemory<byte> element)
        => Word(element, 0).Bind(type => (IccTypeSignature)type switch {
            IccTypeSignature.Curve => Word(element, 8).Bind(count => Part(element, 12, 2L * count)).Map(Tabulated),
            IccTypeSignature.ParametricCurve =>
                from function in Word(element, 8).Map(static word => word >> 16).Filter(static function => function < s_parameters.Count)
                from held in Numbers(element, 12, s_parameters[(int)function])
                from curve in IccCurve.Of(function, held)
                select (Func<float, float>)curve.Light,
            _ => None,
        });

    private static Func<float, float> Tabulated(ReadOnlyMemory<byte> entries) {
        int last = entries.Length / sizeof(ushort) - 1;
        float Entry(int at) => BinaryPrimitives.ReadUInt16BigEndian(entries.Span[(sizeof(ushort) * at)..]);
        return last switch {
            < 0 => static signal => signal,
            0 => signal => float.Pow(signal, Entry(0) / 256f),
            _ => signal => {
                float position = signal * last;
                int left = int.Min((int)position, last - 1);
                return float.Lerp(Entry(left), Entry(left + 1), position - left) / ushort.MaxValue;
            },
        };
    }

    private Option<Seq<float>> Numbers(IccProfileTag tag, IccTypeSignature type, int start, int count)
        => Elements.Find(tag).Filter(element => Word(element, 0) == Some((uint)type)).Bind(element => Numbers(element, start, count));

    private static Option<Seq<float>> Numbers(ReadOnlyMemory<byte> element, int start, int count)
        => toSeq(Range(0, count)).Traverse(at => Word(element, start + sizeof(uint) * at).Map(static word => unchecked((int)word) / 65536f)).As();

    private static Option<uint> Word(ReadOnlyMemory<byte> data, long at) => Part(data, at, sizeof(uint)).Map(static word => BinaryPrimitives.ReadUInt32BigEndian(word.Span));

    private static Option<ReadOnlyMemory<byte>> Part(ReadOnlyMemory<byte> data, long offset, long size)
        => offset >= 0 && size >= 0 && offset + size <= data.Length ? data.Slice((int)offset, (int)size) : None;
}
