using System.Buffers.Binary;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Text;
using SixLabors.ImageSharp.ColorProfiles;
using SixLabors.ImageSharp.Metadata.Profiles.Cicp;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using Wacton.Unicolour;

namespace Rasm.Imaging.Color;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ColorEncoding(Gamut Gamut, Transfer Transfer) {
    public static ColorEncoding Srgb { get; } = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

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
        => (float)(Transfer.Range.WhiteLuminance / target.Transfer.Range.WhiteLuminance) switch {
            _ when this == target => ColorTransform.Of([]),
            1f when Gamut == target.Gamut => ColorTransform.Of([Transfer.Decode, target.Transfer.Encode]),
            var scale => ColorTransform.Of([Transfer.Decode, new ColorTransform.Affine(Gamut.MatrixTo(target.Gamut) * Matrix4x4.CreateScale(scale)), target.Transfer.Encode]),
        };

    // --- [ICC]

    private const float CurveTolerance = 5e-4f;
    private const float ColorantTolerance = 2e-3f;

    private static readonly Vector3 s_d50 = new(KnownIlluminants.D50Icc.X, KnownIlluminants.D50Icc.Y, KnownIlluminants.D50Icc.Z);
    private static readonly Configuration s_pcs = new(xyzConfig: new XyzConfiguration(new WhitePoint(KnownIlluminants.D50Icc.X, KnownIlluminants.D50Icc.Y, KnownIlluminants.D50Icc.Z)));
    private static readonly Seq<(Gamut Gamut, Matrix4x4 Colorants)> s_colorants = Gamut.Known.Map(static gamut => (gamut, Colorants(gamut))).Strict();

    public static Option<ColorEncoding> Of(IccProfile profile)
        => IccTags.Of(profile.ToByteArray()).Filter(static tags => !tags.Holds(IccProfileTag.AToB0)).Bind(tags => profile.Header.DataColorSpace switch {
            IccColorSpaceType.Rgb =>
                from gamut in Primaries(tags)
                from red in tags.Curve(IccProfileTag.RedTrc)
                from green in tags.Curve(IccProfileTag.GreenTrc)
                from blue in tags.Curve(IccProfileTag.BlueTrc)
                from transfer in Matched(red, green, blue)
                select new ColorEncoding(gamut, transfer),
            IccColorSpaceType.Gray =>
                from curve in tags.Curve(IccProfileTag.GrayTrc)
                from transfer in Matched(curve)
                select new ColorEncoding(Gamut.StandardRgb, transfer),
            _ => None,
        });

    public Option<IccProfile> Icc(DateTimeOffset created = default)
        => from curve in Trc
           from red in Xyz(Colorants(Gamut).X.AsVector3())
           from green in Xyz(Colorants(Gamut).Y.AsVector3())
           from blue in Xyz(Colorants(Gamut).Z.AsVector3())
           from profile in Profile(IccColorSpaceType.Rgb, [
               ([IccProfileTag.RedMatrixColumn], red), ([IccProfileTag.GreenMatrixColumn], green), ([IccProfileTag.BlueMatrixColumn], blue),
               ([IccProfileTag.RedTrc, IccProfileTag.GreenTrc, IccProfileTag.BlueTrc], curve),
           ], created.UtcDateTime)
           select profile;

    internal Option<IccProfile> Gray(DateTimeOffset created)
        => Trc.Bind(curve => Profile(IccColorSpaceType.Gray, [([IccProfileTag.GrayTrc], curve)], created.UtcDateTime));

    private Option<byte[]> Trc
        => IccCurve.Of(Transfer).Bind(static curve => (curve.Offset is 0f ? Seq(curve.Gamma) : Seq(curve.Gamma, curve.Scale, curve.Offset, curve.Slope, curve.Joint)).Traverse(static value => S15Fixed16(value)).As()
            .Map(words => Element(IccTypeSignature.ParametricCurve, [curve.Offset is 0f ? 0u : 3u << 16, .. words])));

    private static Option<Transfer> Matched(params ReadOnlySpan<Func<float, float>> curves) {
        float[] signals = [.. Enumerable.Range(0, 33).Select(static step => step / 32f)];
        Seq<Seq<float>> lights = toSeq(curves.ToArray()).Map(curve => toSeq(signals).Map(curve).Strict()).Strict();
        Option<Transfer> measured = lights.Head.Bind(static held => held[16] is > 0f and < 1f and var middle
            ? Transfer.Gamma.Of(float.Round(-float.Log2(middle), 4, MidpointRounding.ToEven)).ToOption().Map(static Transfer (gamma) => gamma)
            : None);
        return (Seq<Transfer>(new Transfer.Linear(), Transfer.Gamma.Srgb, Transfer.Gamma.Rec709) + measured.ToSeq()).Find(candidate => IccCurve.Of(candidate).Exists(curve =>
            lights.ForAll(held => held.Zip(toSeq(signals)).ForAll(pair => float.Abs(pair.First - curve.Light(pair.Second)) < CurveTolerance))));
    }

    private static Option<Gamut> Primaries(IccTags tags)
        => from red in tags.Xyz(IccProfileTag.RedMatrixColumn)
           from green in tags.Xyz(IccProfileTag.GreenMatrixColumn)
           from blue in tags.Xyz(IccProfileTag.BlueMatrixColumn)
           let nearest = s_colorants.Map(known => (known.Gamut, Distance: Apart(known.Colorants.X, red) + Apart(known.Colorants.Y, green) + Apart(known.Colorants.Z, blue)))
               .AsEnumerable().MinBy(static known => known.Distance)
           from gamut in nearest.Distance < ColorantTolerance ? Some(nearest.Gamut) : Stated(tags, red, green, blue)
           select gamut;

    private static Option<Gamut> Stated(IccTags tags, Vector3 red, Vector3 green, Vector3 blue)
        => from adapted in tags.Matrix(IccProfileTag.ChromaticAdaptation) | tags.Xyz(IccProfileTag.MediaWhitePoint).Map(static white => Adapted(new WhitePoint(white.X, white.Y, white.Z)))
           from native in Matrix4x4.Invert(adapted, out Matrix4x4 inverse) ? Some(inverse) : None
           let white = Vector3.Transform(s_d50, native)
           from gamut in Gamut.Of(
               Chroma(Vector3.Transform(red, native)), Chroma(Vector3.Transform(green, native)), Chroma(Vector3.Transform(blue, native)),
               new WhitePoint(white.X, white.Y, white.Z)).ToOption()
           select gamut;

    private static Chromaticity Chroma(Vector3 xyz) {
        float sum = Vector3.Dot(xyz, Vector3.One);
        return new(xyz.X / sum, xyz.Y / sum);
    }

    private static float Apart(Vector4 known, Vector3 stated) => Vector3.Dot(Vector3.Abs(known.AsVector3() - stated), Vector3.One);

    private static Matrix4x4 Colorants(Gamut gamut) => Gamut.Columns(gamut.Configuration, ColourSpace.RgbLinear, s_pcs, ColourSpace.Xyz);

    private static Matrix4x4 Adapted(WhitePoint white) => Gamut.Columns(new Configuration(xyzConfig: new XyzConfiguration(white)), ColourSpace.Xyz, s_pcs, ColourSpace.Xyz);

    private Option<IccProfile> Profile(IccColorSpaceType space, Seq<(Seq<IccProfileTag> Tags, byte[] Data)> channels, DateTime created) {
        Matrix4x4 adaptation = Matrix4x4.Transpose(Adapted(Gamut.Configuration.Rgb.WhitePoint));
        return from white in Xyz(s_d50)
               from chad in Seq(adaptation.X, adaptation.Y, adaptation.Z).Bind(static row => Seq(row.X, row.Y, row.Z)).Traverse(static value => S15Fixed16(value)).As()
               from illuminant in Seq(s_d50.X, s_d50.Y, s_d50.Z).Traverse(static value => S15Fixed16(value)).As()
               let elements = Seq<(Seq<IccProfileTag> Tags, byte[] Data)>(
                   ([IccProfileTag.ProfileDescription], MultiLocalizedUnicode(string.Join(' ', Gamut.Configuration.Rgb.Name, Transfer.ToValue()))),
                   ([IccProfileTag.Copyright], MultiLocalizedUnicode("No copyright")),
                   ([IccProfileTag.MediaWhitePoint], white),
                   ([IccProfileTag.ChromaticAdaptation], Element(IccTypeSignature.S15Fixed16Array, chad))) + channels
               let count = elements.Bind(static element => element.Tags).Count
               let start = 128 + sizeof(uint) * (1 + 3 * count)
               let laid = elements.Fold(
                   (Table: Seq<uint>(), Body: (byte[])[]),
                   (layout, element) => (
                       layout.Table.Concat(element.Tags.Bind(tag => Seq((uint)tag, (uint)(start + layout.Body.Length), (uint)element.Data.Length))),
                       [.. layout.Body, .. element.Data, .. new byte[-element.Data.Length & 3]]))
               select Identified([
                   .. BigEndian([
                       (uint)(start + laid.Body.Length), 0, 0x04400000, (uint)IccProfileClass.DisplayDevice, (uint)space, (uint)IccColorSpaceType.CieXyz,
                       (uint)((created.Year << 16) | created.Month), (uint)((created.Day << 16) | created.Hour), (uint)((created.Minute << 16) | created.Second), BinaryPrimitives.ReadUInt32BigEndian("acsp"u8),
                       .. new uint[6], (uint)IccRenderingIntent.Perceptual, .. illuminant, .. new uint[12], (uint)count, .. laid.Table,
                   ]),
                   .. laid.Body,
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

    private static byte[] MultiLocalizedUnicode(string text) => [
        .. Element(IccTypeSignature.MultiLocalizedUnicode, [1, 12, BinaryPrimitives.ReadUInt32BigEndian("enUS"u8), (uint)(sizeof(char) * text.Length), 28]), .. Encoding.BigEndianUnicode.GetBytes(text),
    ];

    private static byte[] BigEndian(Seq<uint> words) {
        uint[] ordered = [.. words];
        Span<uint> reversed = BitConverter.IsLittleEndian ? ordered : [];
        BinaryPrimitives.ReverseEndianness(reversed, reversed);
        return MemoryMarshal.AsBytes(ordered.AsSpan()).ToArray();
    }
}

internal sealed record IccCurve(float Gamma, float Scale = 1f, float Offset = 0f, float Slope = 0f, float Joint = 0f, float Lift = 0f, float Toe = 0f) {
    public float Light(float signal) => signal >= Joint ? float.Pow(float.Max(Scale * signal + Offset, 0f), Gamma) + Lift : Slope * signal + Toe;

    public float Signal(float light) => light >= Light(Joint) ? (float.Pow(light - Lift, 1f / Gamma) - Offset) / Scale : (light - Toe) / Slope;

    public static Option<IccCurve> Of(Transfer transfer)
        => transfer.Switch(
            linear: static _ => Some(new IccCurve(1f)),
            gamma: static gamma => {
                (Vector3 knee, Vector3 slope) = ExponentStyle.Joint(new(gamma.Exponent), new(gamma.Offset));
                return Some(gamma.Offset is 0f
                    ? new IccCurve(gamma.Exponent)
                    : new IccCurve(gamma.Exponent, 1f / (1f + gamma.Offset), gamma.Offset / (1f + gamma.Offset), slope.X, knee.X));
            },
            pq: static _ => None,
            hlg: static _ => None,
            acesCc: static _ => None,
            log: static _ => None);

    public static Option<IccCurve> Of(uint function, Seq<float> held)
        => function switch {
            0 => new IccCurve(held[0]),
            1 => new IccCurve(held[0], held[1], held[2], Joint: -held[2] / held[1]),
            2 => new IccCurve(held[0], held[1], held[2], Joint: -held[2] / held[1], Lift: held[3], Toe: held[3]),
            3 => new IccCurve(held[0], held[1], held[2], held[3], held[4]),
            4 => new IccCurve(held[0], held[1], held[2], held[3], held[4], held[5], held[6]),
            _ => Option<IccCurve>.None,
        };
}

internal sealed record IccTags(HashMap<uint, ReadOnlyMemory<byte>> Elements) {
    private static readonly Seq<int> s_parameters = [1, 3, 4, 5, 7];

    public static Option<IccTags> Of(ReadOnlyMemory<byte> data)
        => from count in Word(data, 128).Filter(count => count <= (data.Length - 132) / 12)
           from rows in toSeq(Range(0, (int)count)).Map(static row => 132 + 12 * row).Traverse(at =>
               from tag in Word(data, at)
               from offset in Word(data, at + 4)
               from size in Word(data, at + 8)
               from element in Part(data, offset, size)
               select (tag, element)).As()
           select new IccTags(toHashMap(rows));

    public bool Holds(IccProfileTag tag) => Elements.ContainsKey((uint)tag);

    public Option<Vector3> Xyz(IccProfileTag tag) => Numbers(tag, IccTypeSignature.Xyz, 8, 3).Map(static held => new Vector3(held[0], held[1], held[2]));

    public Option<Matrix4x4> Matrix(IccProfileTag tag)
        => Numbers(tag, IccTypeSignature.S15Fixed16Array, 8, 9).Map(static held => new Matrix4x4(held[0], held[3], held[6], 0f, held[1], held[4], held[7], 0f, held[2], held[5], held[8], 0f, 0f, 0f, 0f, 1f));

    public Option<Func<float, float>> Curve(IccProfileTag tag)
        => Elements.Find((uint)tag).Bind(element => Word(element, 0).Bind(type => (IccTypeSignature)type switch {
            IccTypeSignature.Curve => Word(element, 8).Bind(count => Part(element, 12, 2L * count)).Map(Tabulated),
            IccTypeSignature.ParametricCurve =>
                from function in Word(element, 8).Map(static word => word >> 16).Filter(static function => function < s_parameters.Count)
                from held in Numbers(tag, IccTypeSignature.ParametricCurve, 12, s_parameters[(int)function])
                from curve in IccCurve.Of(function, held)
                select (Func<float, float>)curve.Light,
            _ => None,
        }));

    private static Func<float, float> Tabulated(ReadOnlyMemory<byte> entries) {
        int last = entries.Length / sizeof(ushort) - 1;
        float Entry(int at) => BinaryPrimitives.ReadUInt16BigEndian(entries.Span[(sizeof(ushort) * at)..]);
        return last switch {
            < 0 => static signal => signal,
            0 => signal => float.Pow(signal, Entry(0) / 256f),
            _ => signal => {
                float position = float.Min(signal * last, last - 1);
                return float.Lerp(Entry((int)position), Entry((int)position + 1), signal * last - (int)position) / ushort.MaxValue;
            },
        };
    }

    private Option<Seq<float>> Numbers(IccProfileTag tag, IccTypeSignature type, int start, int count)
        => Elements.Find((uint)tag).Filter(element => Word(element, 0) == Some((uint)type))
            .Bind(element => toSeq(Range(0, count)).Traverse(at => Word(element, start + sizeof(uint) * at).Map(static word => unchecked((int)word) / 65536f)).As());

    private static Option<uint> Word(ReadOnlyMemory<byte> data, long at) => Part(data, at, sizeof(uint)).Map(static word => BinaryPrimitives.ReadUInt32BigEndian(word.Span));

    private static Option<ReadOnlyMemory<byte>> Part(ReadOnlyMemory<byte> data, long offset, long size) => offset >= 0 && size >= 0 && offset + size <= data.Length ? data.Slice((int)offset, (int)size) : None;
}
