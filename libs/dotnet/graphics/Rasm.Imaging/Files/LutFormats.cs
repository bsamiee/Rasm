using System.Buffers;
using System.Buffers.Binary;
using System.Collections;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using System.Xml.Linq;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.PixelFormats;
using TinyEXR;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class LutFormat {
    public static readonly LutFormat Cube = Text("cube", ParseCube, static (table, name) =>
        from parts in Parts(table)
        let both = parts.Curve.IsSome && parts.Lattice.IsSome
        where !both || (parts.Curve.ForAll(static curve => Uniform(curve.DomainMinimum, curve.DomainMaximum))
            && parts.Lattice.ForAll(static lattice => Uniform(lattice.DomainMinimum, lattice.DomainMaximum)))
        let head = string.Concat(
            both ? $"# {name}\n" : $"TITLE \"{name}\"\n",
            parts.Curve.Map(curve => string.Create(CultureInfo.InvariantCulture,
                $"{Lut1DSize} {curve.Length}\n{Bounded(Some(Lut1DInputRange).Filter(_ => both), curve.DomainMinimum, curve.DomainMaximum)}")).IfNone(""),
            parts.Lattice.Map(lattice => string.Create(CultureInfo.InvariantCulture,
                $"{Lut3DSize} {lattice.Size}\n{Bounded(Some(Lut3DInputRange).Filter(_ => both), lattice.DomainMinimum, lattice.DomainMaximum)}")).IfNone(""))
        select parts.Curve.Map(curve => new Section(head, curve.Data.Length, 3, at => curve.Data[at])).ToSeq()
            + parts.Lattice.Map(lattice => new Section(both ? "" : head, lattice.Data.Length, 3, at => lattice.Data[at])).ToSeq(), shaped: true);
    public static readonly LutFormat Spi1d = Text("spi1d", ParseSpi1d, RenderSpi1d);
    public static readonly LutFormat Spi3d = Text("spi3d", static text =>
        from scan in Scan.Of(text, [SpiLut])
        from header in Fault.Unless(scan.Keywords.ContainsKey(SpiLut), ImagingReason.Missing, SpiLut)
        from size in (scan.Row(0) is [3f, 3f] ? Sized(scan.Row(1), 3) : None).ToFin(Fault.Of(ImagingReason.Malformed, SpiLut, scan.Line(1)))
        from rows in scan.Table(2, 6, Cubed(size))
        from samples in Placed(rows, size, scan.Line)
        from table in Lattice(size, samples, s_unitDomain)
        select table, RenderSpi3d);
    public static readonly LutFormat SpiMatrix = Text("spimtx", static text =>
        from scan in Scan.Of(text, [])
        from _ in Fault.Unless(scan.Keywords.IsEmpty, ImagingReason.Malformed, scan.Keywords.Count)
        from values in scan.Table(0, 4, 3)
        let matrix = Homogeneous(values, 4)
        select (ColorTransform)new ColorTransform.Affine(matrix with { Translation = matrix.Translation / ushort.MaxValue }), RenderSpiMatrix);
    public static readonly LutFormat Autodesk = Text("3dl", Parse3dl, Render3dl);
    public static readonly LutFormat CineSpace = Text("csp", ParseCsp, RenderCsp, shaped: true);
    public static readonly LutFormat Clf = ProcessList(ProcessLists.Dialect.Clf);
    public static readonly LutFormat Ctf = ProcessList(ProcessLists.Dialect.Ctf);
    public static readonly LutFormat ColorCorrection = Correction("cc", []);
    public static readonly LutFormat ColorCorrectionCollection = Correction("ccc", ["ColorCorrectionCollection"]);
    public static readonly LutFormat ColorDecisionList = Correction("cdl", ["ColorDecisionList", "ColorDecision"]);
    public static readonly LutFormat Hald = Lookup("hald", static edge => edge.IsPerfectSquare() ? Some(edge * (int)float.Sqrt(edge)) : None, static (tile, _) => tile);
    public static readonly LutFormat KeyShotLookup = Lookup("keyshot-lookup", static edge => Some(edge * edge),
        static (tile, edge) => edge * (tile % edge) + edge - 1 - tile / edge);
    public static readonly LutFormat DirectDrawSurface = new(Dds, $".{Dds}", ParseDds, static (table, _, _) => Written(
        UnitLattice(table).Filter(static lattice => DdsHeader + sizeof(uint) * Cubed(lattice.Size) <= System.Array.MaxLength
            && !lattice.Data.ContainsAnyExceptInRange(0f, SharedExponent.Peak)),
        Dds,
        static (lattice, stream) => IO.lift(() => {
            byte[] file = new byte[DdsHeader + sizeof(uint) * (int)Cubed(lattice.Size)];
            Seq<(int Offset, int Value)> fields = [
                (4, 124), (8, 0x80100F), (12, lattice.Size), (16, lattice.Size), (20, sizeof(uint) * lattice.Size), (24, lattice.Size),
                (76, 32), (80, 4), (108, 0x1008), (112, 0x200000), (128, DdsShared), (132, 4), (140, 1),
            ];
            "DDS "u8.CopyTo(file);
            "DX10"u8.CopyTo(file.AsSpan(84));
            fields.Iter(field => BinaryPrimitives.WriteInt32LittleEndian(file.AsSpan(field.Offset), field.Value));
            MemoryMarshal.Cast<float, Vector3>(lattice.Data).Into(MemoryMarshal.Cast<byte, uint>(file.AsSpan(DdsHeader)), default(SharedExponent));
            return file;
        }).Bind(bytes => ImageFile.Sent(stream, bytes))), writesShapedLattice: false);

    private const string Dds = "dds";
    private const int DdsHeader = 148;
    private const int DdsShared = 67;
    private const string Lut1DSize = "LUT_1D_SIZE";
    private const string Lut3DSize = "LUT_3D_SIZE";
    private const string DomainMin = "DOMAIN_MIN";
    private const string DomainMax = "DOMAIN_MAX";
    private const string Lut1DInputRange = "LUT_1D_INPUT_RANGE";
    private const string Lut3DInputRange = "LUT_3D_INPUT_RANGE";
    private const string Version = "Version";
    private const string From = "From";
    private const string Length = "Length";
    private const string Components = "Components";
    private const string SpiLut = "SPILUT";
    private const string CspLut = "CSPLUTV100";
    private const string Csp1D = "1D";
    private const string Csp3D = "3D";
    private const string MetadataBegin = "BEGIN METADATA";
    private const string MetadataEnd = "END METADATA";
    private const string Mesh = "Mesh";
    internal static readonly (Vector3 Low, Vector3 High) s_unitDomain = (Vector3.Zero, Vector3.One);
    private static readonly SearchValues<char> s_breaks = SearchValues.Create("\r\n");

    public string Extension { get; }

    public Func<ReadOnlyMemory<byte>, Fin<ColorTransform>> Decode { get; }

    public Func<ColorTransform, string, FileMetadata, Fin<Func<Stream, IO<Unit>>>> Encode { get; }

    internal bool WritesShapedLattice { get; }

    public static IO<ColorTransform> Read(string path)
        => (from bytes in IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token))
            let extension = Path.GetExtension(path)
            from table in IO.lift(toSeq(Items).Filter(format => string.Equals(format.Extension, extension, StringComparison.OrdinalIgnoreCase))
                .FoldWhile(Fin.Fail<ColorTransform>(Fault.Of(ImagingReason.UnknownFormat, path)), (_, format) => format.Decode(bytes), static step => step.State.IsFail))
            select table)
            | @catch(
                static error => error.HasException<IOException>() || error.HasException<UnauthorizedAccessException>(),
                error => IO.fail<ColorTransform>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static Fin<Func<Stream, IO<Unit>>> Written<T>(Option<T> content, string key, Func<T, Stream, IO<Unit>> write)
        => content.ToFin(Fault.Of(ImagingReason.Unsupported, key)).Map<Func<Stream, IO<Unit>>>(held => stream => write(held, stream));

    // --- [PROCESS_LISTS]

    private static LutFormat ProcessList(ProcessLists.Dialect dialect)
        => Xml(dialect.Key, document => ProcessLists.Read(document, dialect), (table, name) => ProcessLists.Written(table, name, dialect), shaped: true);

    private static LutFormat Correction(string key, Seq<string> ancestors) => Xml(key, ProcessLists.Corrected, (table, name) => ProcessLists.Correction(table, name, ancestors));

    private static LutFormat Xml(string key, Func<XDocument, Fin<ColorTransform>> read, Func<ColorTransform, string, Option<XElement>> write, bool shaped = false)
        => new(key, $".{key}", bytes => ProcessLists.Loaded(bytes).Bind(read), (table, name, _) => Written(write(table, name), key, ProcessLists.Saved), shaped);

    // --- [CUBE]

    private static Fin<ColorTransform> ParseCube(Memory<char> text)
        => from scan in Scan.Of(text, ["TITLE", Lut1DSize, Lut3DSize, DomainMin, DomainMax, Lut1DInputRange, Lut3DInputRange])
           let sized = fun(static (string value) => Numbers(value).Bind(static held => Sized(held, 1)))
           from stated in (
                   scan.Stated(Lut1DSize, sized), scan.Stated(Lut3DSize, sized), scan.Stated(DomainMin, Triple), scan.Stated(DomainMax, Triple),
                   scan.Stated(Lut1DInputRange, Interval), scan.Stated(Lut3DInputRange, Interval))
               .Apply(static (curve, lattice, low, high, curveRange, latticeRange)
                   => (Curve: curve, Lattice: lattice, Domain: (low.IfNone(Vector3.Zero), high.IfNone(Vector3.One)), CurveRange: curveRange, LatticeRange: latticeRange))
               .As()
           from _ in Fault.Unless(stated.Curve.IsSome || stated.Lattice.IsSome, ImagingReason.Missing, (Lut1DSize, Lut3DSize))
           let length = stated.Curve.IfNone(0)
           from rows in scan.Table(0, 3, (Int128)length + Cubed(stated.Lattice.IfNone(0)))
           from steps in (stated.Curve.ToSeq().Map(_ => Curve(rows.AsMemory(0, 3 * length), stated.CurveRange.IfNone(stated.Domain)))
                   + stated.Lattice.ToSeq().Map(size => Lattice(size, rows.AsMemory(3 * length), stated.LatticeRange.IfNone(stated.Domain))))
               .Traverse(static step => step).As()
           select ColorTransform.Of(steps);

    private static string Bounded(Option<string> range, Vector3 minimum, Vector3 maximum)
        => (minimum, maximum) == s_unitDomain ? "" : range.Match(
            Some: keyword => string.Create(CultureInfo.InvariantCulture, $"{keyword} {minimum.X} {maximum.X}\n"),
            None: () => $"{DomainMin} {Spaced(minimum)}\n{DomainMax} {Spaced(maximum)}\n");

    // --- [SPI]

    private static Fin<ColorTransform> ParseSpi1d(Memory<char> text)
        => from scan in Scan.Of(text, [Version, From, Length, Components, "{", "}"])
           from stated in (
                   scan.Stated(Version, static value => value is "1" ? Some(unit) : None),
                   scan.Stated(From, Interval),
                   scan.Stated(Length, Single<int>).Bind(static length => length.ToFin(Fault.Of(ImagingReason.Missing, Length))),
                   scan.Stated(Components, static value => Single<int>(value).Filter(static width => width is 1 or 2 or 3))
                       .Bind(static width => width.ToFin(Fault.Of(ImagingReason.Missing, Components))))
               .Apply(static (_, domain, length, width) => (Domain: domain.IfNone(s_unitDomain), Length: length, Width: width))
               .As()
           from rows in scan.Table(0, stated.Width, stated.Length)
           from table in Curve(stated.Width is 3 ? rows : Rows(stated.Length,
                   (row, channel) => (stated.Width, channel) switch { (1, _) => rows[row], (_, 2) => 0f, _ => rows[2 * row + channel] }), stated.Domain)
           select table;

    private static Option<Seq<Section>> RenderSpi1d(ColorTransform table, string name)
        => from curve in Parts(table).Bind(static parts => parts.Curve.Filter(held => parts.Lattice.IsNone && Uniform(held.DomainMinimum, held.DomainMaximum)))
           let width = Enumerable.Range(0, curve.Length).All(row => curve.Data.Slice(3 * row, 3) is [var red, var green, var blue] && red == green && red == blue) ? 1 : 3
           select Seq(
               new Section(
                   string.Create(CultureInfo.InvariantCulture,
                       $"{Version} 1\n{From} {curve.DomainMinimum.X} {curve.DomainMaximum.X}\n{Length} {curve.Length}\n{Components} {width}\n{{\n"),
                   width * curve.Length, width, at => curve.Data[at * 3 / width]),
               new Section("}\n", 0, 1, static _ => 0f));

    private static Option<Seq<Section>> RenderSpi3d(ColorTransform table, string name)
        => UnitLattice(table).Map(static lattice => Seq(new Section(
            string.Create(CultureInfo.InvariantCulture, $"{SpiLut} 1.0\n3 3\n{lattice.Size} {lattice.Size} {lattice.Size}\n"),
            2 * lattice.Data.Length, 6,
            at => (Node: at / 6, Column: at % 6) switch {
                (var node, 0) => node % lattice.Size,
                (var node, 1) => node / lattice.Size % lattice.Size,
                (var node, 2) => node / lattice.Size / lattice.Size,
                var (node, column) => lattice.Data[3 * node + column - 3],
            })));

    private static Fin<float[]> Placed(float[] rows, int size, Func<int, Option<int>> line) {
        int count = rows.Length / 6;
        float[] samples = GC.AllocateUninitializedArray<float>(3 * count);
        BitArray placed = new(count);
        for (int row = 0; row < count; row++) {
            Vector3 index = new(rows.AsSpan(6 * row, 3));
            int node = Vector3.Clamp(Vector3.Truncate(index), Vector3.Zero, new Vector3(size - 1)) == index
                ? ((int)index.Z * size + (int)index.Y) * size + (int)index.X : -1;
            if (node < 0 || placed[node]) return Fault.Of(ImagingReason.Malformed, index, line(row + 2));

            placed[node] = true;
            rows.AsSpan(6 * row + 3, 3).CopyTo(samples.AsSpan(3 * node));
        }

        return samples;
    }

    private static Option<Seq<Section>> RenderSpiMatrix(ColorTransform table, string name)
        => from matrix in table.Steps is [ColorTransform.Affine held] ? Some(held.Matrix) : None
           let scaled = matrix with { Translation = matrix.Translation * ushort.MaxValue }
           select Seq(new Section("", 12, 4, at => scaled[at % 4, at / 4]));

    // --- [AUTODESK]

    private static Fin<ColorTransform> Parse3dl(Memory<char> text)
        => from scan in Scan.Of(text, [])
           from mesh in (Edge(scan.Rows.Length).Map(static size => (Start: 0, Size: size)) | Edge(scan.Rows.Length - 1).Map(static size => (Start: 1, Size: size)))
               .ToFin(Fault.Of(ImagingReason.Miscounted, scan.Rows.Length))
           from shaper in mesh.Start is 0 ? Option<ColorTransform>.None : Shaper(scan.Row(0), scan.Line(0))
           from rows in scan.Table(mesh.Start, 3, Cubed(mesh.Size))
           let range = (Low: TensorPrimitives.Min(rows), High: TensorPrimitives.Max(rows))
           from stated in scan.Stated(Mesh, static value => Numbers(value).Bind(static held =>
               held is [_, >= 8f and <= 16f and var output] && float.IsInteger(output) ? Some((int)output) : None))
           from bits in (stated | Inferred(range.High)).ToFin(Fault.Of(ImagingReason.Range, range.High))
           from levels in Quantizer.Validated(1 << bits)
           from valid in Fault.Unless(range.Low >= 0f && TensorPrimitives.IsIntegerAll(rows), ImagingReason.Malformed, range.Low)
           from table in Lattice(mesh.Size, Transposed(rows, mesh.Size, 1f / levels.MaxCode), s_unitDomain)
           select ColorTransform.Of(shaper.ToSeq().Add(table));

    private static Fin<Option<ColorTransform>> Shaper(float[] codes, Option<int> line)
        => from valid in Fault.Unless(TensorPrimitives.IsIntegerAll(codes) && TensorPrimitives.Min(codes) >= 0f, ImagingReason.Malformed, Mesh, line)
           let maximum = TensorPrimitives.Max(codes)
           let peak = Inferred(maximum).Map(static bits => (float)((1 << bits) - 1)).IfNone(maximum)
           from signal in Fault.Unless(peak > 0f, ImagingReason.Range, maximum, line)
           let identity = Distance.Chebyshev(codes, Generate.LinearSpacedMap(codes.Length, 0d, peak, static value => (float)value)) <= 0.5f
           from curve in identity ? Option<ColorTransform>.None : Curve(Rows(codes.Length, (row, _) => codes[row] / peak), s_unitDomain).Map(Some)
           select curve;

    private static Option<Seq<Section>> Render3dl(ColorTransform table, string name)
        => from parts in Parts(table)
           from lattice in parts.Lattice
           where (lattice.DomainMinimum, lattice.DomainMaximum) == s_unitDomain && !lattice.Data.ContainsAnyExceptInRange(0f, 1f)
           where parts.Curve.ForAll(static curve => (curve.DomainMinimum, curve.DomainMaximum) == s_unitDomain
               && !curve.Data.ContainsAnyExceptInRange(0f, 1f) && Enumerable.Range(0, curve.Length).All(row =>
                   curve.Data.Slice(3 * row, 3) is [var red, var green, var blue] && red == green && green == blue))
           from mesh in (parts.Curve.IsSome ? OutputDepth.UInt16 : OutputDepth.UInt10).Levels
           let peak = TensorPrimitives.Max(lattice.Data)
           let depths = Seq(OutputDepth.UInt12, OutputDepth.UInt16).Choose(static depth => depth.Levels.Map(levels => (depth.Bits, Levels: levels)))
           let legible = depths.Find(held => Inferred(float.Round(peak * held.Levels.MaxCode, MidpointRounding.AwayFromZero)) == Some(held.Bits))
           from depth in legible | depths.Last
           let ramp = Quantized(parts.Curve.Match(Some: static curve => curve.Channel(0).ToArray(),
               None: () => Generate.LinearSpacedMap(lattice.Size, 0d, 1d, static value => (float)value)), mesh)
           where parts.Curve.IsNone || Inferred(TensorPrimitives.Max(ramp)) == Some(OutputDepth.UInt16.Bits)
           let codes = Quantized(Transposed(lattice.Data.ToArray(), lattice.Size, 1f), depth.Levels)
           select Seq(
               new Section(legible.IsSome ? "" : string.Create(CultureInfo.InvariantCulture, $"{Mesh} {int.Log2(lattice.Size - 1)} {depth.Bits}\n"),
                   ramp.Length, ramp.Length, at => ramp[at]),
               new Section("", codes.Length, 3, at => codes[at]));

    private static float[] Quantized(float[] values, Quantizer levels) {
        levels.Coded(values, values);
        return values;
    }

    private static Option<int> Inferred(float maximum) => maximum < 128f ? None : Seq(8, 10, 12).Find(bits => maximum <= 2f * ((1 << bits) - 1) + 1f) | Some(16);

    // --- [CINESPACE]

    private static Fin<ColorTransform> ParseCsp(Memory<char> text) {
        Metadata(text.Span).ReplaceAnyExcept(s_breaks, ' ');
        return from scan in Scan.Of(text, [CspLut, Csp1D, Csp3D])
               let cube = scan.Keywords.ContainsKey(Csp3D)
               from _ in Fault.Unless(scan.Keywords.ContainsKey(CspLut) && scan.Keywords.ContainsKey(Csp1D) != cube, ImagingReason.Malformed, CspLut)
               from prelut in Prelut(scan)
               let sizes = scan.Row(prelut.Next)
               from size in Sized(sizes, cube ? 3 : 1).ToFin(Fault.Of(ImagingReason.Malformed, sizes.Length, scan.Line(prelut.Next)))
               from rows in scan.Table(prelut.Next + 1, 3, cube ? Cubed(size) : size)
               let linear = prelut.Channels.ForAll(static channel => channel.Inputs.Length is 2 && channel.Outputs[1] > channel.Outputs[0])
               let reached = fun((float level) => Across(prelut.Channels,
                   held => held.Inputs[0] + (level - held.Outputs[0]) * (held.Inputs[1] - held.Inputs[0]) / (held.Outputs[1] - held.Outputs[0])))
               let domain = linear ? (reached(0f), reached(1f)) : s_unitDomain
               from body in cube ? Lattice(size, rows, domain) : Curve(rows, domain)
               from shaper in Some(prelut.Channels)
                   .Filter(channels => !linear && channels.Exists(static held => !held.Inputs.AsSpan().SequenceEqual(held.Outputs)))
                   .Map(static channels => channels.Map(static held => Sampled(held.Inputs, held.Outputs)).Strict())
                   .Traverse(curves => Curve(Rows(ushort.MaxValue + 1, (row, channel) => curves[channel][row]),
                       (Across(prelut.Channels, static held => held.Inputs[0]), Across(prelut.Channels, static held => held.Inputs[^1]))))
                   .As()
               select ColorTransform.Of(shaper.ToSeq().Add(body));
    }

    private static Span<char> Metadata(Span<char> text)
        => text.IndexOf(MetadataBegin, StringComparison.OrdinalIgnoreCase) is var begin and >= 0
            && text[begin..].IndexOf(MetadataEnd, StringComparison.OrdinalIgnoreCase) is var length and >= 0
            ? text.Slice(begin, length + MetadataEnd.Length)
            : [];

    private static Option<Seq<Section>> RenderCsp(ColorTransform table, string name)
        => from parts in Parts(table)
           let domain = parts.Lattice.Map(static lattice => (Low: lattice.DomainMinimum, High: lattice.DomainMaximum))
               | parts.Curve.Map(static curve => (Low: curve.DomainMinimum, High: curve.DomainMaximum))
           from bounds in domain
           let head = $"{CspLut}\n{(parts.Lattice.IsSome ? Csp3D : Csp1D)}\n\n{MetadataBegin}\n{name}\n{MetadataEnd}\n\n"
           select Seq(0, 1, 2).Bind(channel => {
               (float low, float high) = (bounds.Low[channel], bounds.High[channel]);
               (float[] inputs, float[] outputs) = parts.Curve.Filter(_ => parts.Lattice.IsSome).Match(
                   Some: shaper => (
                       Generate.LinearSpacedMap(shaper.Length, shaper.DomainMinimum[channel], shaper.DomainMaximum[channel], static value => (float)value),
                       System.Array.ConvertAll(shaper.Channel(channel).ToArray(), value => (value - low) / (high - low))),
                   None: () => ([low, high], [0f, 1f]));
               return Seq(
                   new Section(string.Create(CultureInfo.InvariantCulture, $"{(channel is 0 ? head : "")}{inputs.Length}\n"), inputs.Length, inputs.Length, at => inputs[at]),
                   new Section("", outputs.Length, outputs.Length, at => outputs[at]));
           })
           + (parts.Lattice.Map(static lattice => new Section(string.Create(CultureInfo.InvariantCulture, $"\n{lattice.Size} {lattice.Size} {lattice.Size}\n"),
                   lattice.Data.Length, 3, at => lattice.Data[at]))
               | parts.Curve.Map(static curve => new Section(string.Create(CultureInfo.InvariantCulture, $"\n{curve.Length}\n"), curve.Data.Length, 3,
                   at => curve.Data[at]))).ToSeq();

    private static Fin<(Seq<(float[] Inputs, float[] Outputs)> Channels, int Next)> Prelut(Scan scan)
        => Seq(0, 1, 2).FoldM((Channels: Seq<(float[] Inputs, float[] Outputs)>(), Next: 0), (held, channel) =>
            ((scan.Row(held.Next), scan.Row(held.Next + 1), scan.Row(held.Next + 2)) switch {
                ([0f or 1f], _, _) => Some((Inputs: (float[])[0f, 1f], Outputs: (float[])[0f, 1f], Rows: 1)),
                ([>= 2f and var count], var inputs, var outputs) when inputs.Length == count && outputs.Length == count => Some((Inputs: inputs, Outputs: outputs, Rows: 3)),
                _ => None,
            })
            .Filter(static stated => stated.Inputs.Zip(stated.Inputs.Skip(1)).All(static pair => pair.Second > pair.First))
            .ToFin(Fault.Of(ImagingReason.Malformed, channel, scan.Line(held.Next)))
            .Map(stated => (held.Channels.Add((stated.Inputs, stated.Outputs)), held.Next + stated.Rows))).As();

    private static float[] Sampled(float[] inputs, float[] outputs) {
        (double[] x, double[] y) = (System.Array.ConvertAll(inputs, static value => (double)value), System.Array.ConvertAll(outputs, static value => (double)value));
        double Secant(int from, int to) => (y[to] - y[from]) / (x[to] - x[from]);
        CubicSpline spline = CubicSpline.InterpolateHermiteSorted(x, y, x.Length is 2 ? [Secant(0, 1), Secant(0, 1)] : [
            2d * Secant(0, 1) - Secant(0, 2),
            .. Enumerable.Range(0, x.Length - 2).Select(at => Secant(at, at + 2)),
            2d * Secant(x.Length - 2, x.Length - 1) - Secant(x.Length - 3, x.Length - 1),
        ]);
        return Generate.LinearSpacedMap(ushort.MaxValue + 1, x[0], x[^1], value => (float)spline.Interpolate(value));
    }

    // --- [IMAGES]

    private static LutFormat Lookup(string key, Func<int, Option<int>> width, Func<int, int, int> run)
        => new(key, RasterCodec.Png.Suffix,
            bytes => Try.lift(() => SixLabors.ImageSharp.Image.Load<RgbaVector>(bytes.Span)).Run()
                .MapFail(error => Fault.Of(ImagingReason.Refused, key, inner: error)).Bind(image => {
                    using Image<RgbaVector> owned = image;
                    return Edge((long)owned.Width * owned.Height).Filter(edge => width(edge) == owned.Width)
                        .ToFin(Fault.Of(ImagingReason.UnknownFormat, (owned.Width, owned.Height))).Bind(edge => {
                            float[] samples = GC.AllocateUninitializedArray<float>(3 * edge * edge * edge);
                            _ = Parallel.For(0, edge * edge, tile => MemoryMarshal.Cast<RgbaVector, float>(
                                    owned.DangerousGetPixelRowMemory(tile * edge / owned.Width).Span.Slice(tile * edge % owned.Width, edge))
                                .AsSpan2D(edge, 4)[.., ..3].CopyTo(samples.AsSpan(3 * edge * run(tile, edge))));
                            return Lattice(edge, samples, s_unitDomain);
                        });
                }),
            (table, name, metadata) => Written(
                from cube in UnitLattice(table)
                where !cube.Data.ContainsAnyExceptInRange(0f, 1f)
                from extent in width(cube.Size).Bind(columns => PixelExtent.Validated(columns, (int)(Cubed(cube.Size) / columns)).ToOption())
                select (Cube: cube, Extent: extent),
                key,
                (held, stream) => PixelFrame.Filled(held.Extent, new PixelContent.Values(), texels => IO.lift(() => {
                    int edge = held.Cube.Size;
                    texels.Span.Fill(Vector4.One);
                    _ = Parallel.For(0, edge * edge, tile => held.Cube.Data.Slice(3 * edge * run(tile, edge), 3 * edge).AsSpan2D(edge, 3)
                        .CopyTo(MemoryMarshal.Cast<Vector4, float>(texels.Span.GetRowSpan(tile * edge / texels.Width).Slice(tile * edge % texels.Width, edge))
                            .AsSpan2D(edge, 4)[.., ..3]));
                }))
                    .Bind(frame => new ImageFile.Raster(frame, Alpha: false, new RasterCodec.Png(Wide: true))
                        .Write(metadata with { Fields = metadata.Fields.AddOrUpdate("Title", name) }, stream))), writesShapedLattice: false);

    private static Fin<ColorTransform> ParseDds(ReadOnlyMemory<byte> bytes) {
        return from _ in Fault.Unless(bytes.Length >= DdsHeader && bytes.Span.StartsWith("DDS "u8) && bytes.Span[84..].StartsWith("DX10"u8),
                   ImagingReason.Unsupported, bytes.Length)
               let field = fun((int offset) => BinaryPrimitives.ReadInt32LittleEndian(bytes.Span[offset..]))
               let size = field(16)
               let shape = (Height: field(12), Width: size, Depth: field(24), Format: field(128), Dimension: field(132), Count: field(140))
               from volume in Fault.Unless(field(4) is 124 && field(76) is 32 && (field(80) & 4) is not 0 && (field(8) & 0x800000) is not 0
                   && (field(112) & 0x200000) is not 0 && (field(136) & 4) is 0
                   && shape is { Width: >= 2, Format: DdsShared, Dimension: 4, Count: 1 } && shape.Height == size && shape.Depth == size,
                   ImagingReason.Unsupported, shape)
               let length = sizeof(uint) * Cubed(size)
               from complete in Fault.Unless(length <= bytes.Length - DdsHeader, ImagingReason.Unsupported, (bytes.Length, length))
               from table in Lattice(size, Texels(bytes.Span.Slice(DdsHeader, (int)length)), s_unitDomain)
               select table;

        static float[] Texels(ReadOnlySpan<byte> texels) {
            float[] samples = GC.AllocateUninitializedArray<float>(texels.Length / sizeof(uint) * 3);
            MemoryMarshal.Cast<byte, uint>(texels).Into(MemoryMarshal.Cast<float, Vector3>(samples.AsSpan()), default(SharedExponent));
            return samples;
        }
    }

    private readonly struct SharedExponent : IKernel<uint, Vector3>, IKernel<Vector3, uint> {
        public const float Peak = 511f / 512f * 65536f;

        public Vector3 Invoke(uint source)
            => new Vector3(BitHelper.ExtractRange(source, 0, 9), BitHelper.ExtractRange(source, 9, 9), BitHelper.ExtractRange(source, 18, 9))
                * float.ScaleB(1f, (int)BitHelper.ExtractRange(source, 27, 5) - 24);

        public uint Invoke(Vector3 source) {
            float largest = float.Max(source.X, float.Max(source.Y, source.Z));
            int estimate = int.Max(-16, int.CreateSaturating(float.Floor(float.Log2(largest)))) + 16;
            int exponent = float.Truncate(largest * float.ScaleB(1f, 24 - estimate) + 0.5f) is >= 512f ? estimate + 1 : estimate;
            Vector3 mantissa = Vector3.Truncate(source * float.ScaleB(1f, 24 - exponent) + new Vector3(0.5f));
            return (uint)mantissa.X | (uint)mantissa.Y << 9 | (uint)mantissa.Z << 18 | (uint)exponent << 27;
        }
    }

    // --- [TABLES]

    private static Option<(Option<Lut1D> Curve, Option<Lut3D> Lattice)> Parts(ColorTransform table)
        => table.Steps switch {
            [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table: { HalfDomain: false } curve }] => (Some(curve), Option<Lut3D>.None),
            [ColorTransform.Cube { Lattice: var lattice }] => (Option<Lut1D>.None, Some(lattice)),
            [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table: { HalfDomain: false } curve }, ColorTransform.Cube { Lattice: var lattice }]
                => (Some(curve), Some(lattice)),
            _ => None,
        };

    private static Option<Lut3D> UnitLattice(ColorTransform table)
        => table.Steps is [ColorTransform.Cube { Lattice: var lattice }] && (lattice.DomainMinimum, lattice.DomainMaximum) == s_unitDomain ? Some(lattice) : None;

    internal static Fin<ColorTransform> Curve(ReadOnlyMemory<float> rows, (Vector3 Low, Vector3 High) domain, bool halfDomain = false, bool hueAdjust = false)
        => Lut1D.From(rows, domain.Low, domain.High, halfDomain).Map(curve => (ColorTransform)new ColorTransform.ChannelCurve(curve, hueAdjust));

    internal static Fin<ColorTransform> Lattice(int size, ReadOnlyMemory<float> rows, (Vector3 Low, Vector3 High) domain,
        LutInterpolation interpolation = LutInterpolation.Tetrahedral)
        => Lut3D.From(size, rows, domain.Low, domain.High).Map(lattice => (ColorTransform)new ColorTransform.Cube(lattice, interpolation));

    internal static Int128 Cubed(int size) => (Int128)size * size * size;

    private static Option<int> Edge(long count) => Some(int.CreateSaturating(double.Round(double.Cbrt(count), MidpointRounding.ToEven))).Filter(edge => edge >= 2 && Cubed(edge) == count);

    internal static Option<int> Sized(ReadOnlySpan<float> row, int axes)
        => row is [>= 2f and var size, ..] && row.Length == axes && !row.ContainsAnyExcept(size) && float.IsInteger(size) ? Some(int.CreateSaturating(size)) : None;

    internal static bool Uniform(Vector3 minimum, Vector3 maximum) => minimum == new Vector3(minimum.X) && maximum == new Vector3(maximum.X);

    internal static Vector3 Across<T>(Seq<T> channels, Func<T, float> channel) => new(channel(channels[0]), channel(channels[1]), channel(channels[2]));

    internal static float[] Rows(int length, Func<int, int, float> value) => [.. Enumerable.Range(0, 3 * length).Select(at => value(at / 3, at % 3))];

    internal static Matrix4x4 Homogeneous(float[] values, int columns) {
        Vector4 Row(int row) => new(new Vector3(values.AsSpan(row * columns, 3)), columns is 4 ? values[4 * row + 3] : 0f);
        return Matrix4x4.Transpose(Matrix4x4.Create(Row(0), Row(1), Row(2), Vector4.UnitW));
    }

    internal static float[] Transposed(float[] values, int edge, float scale) {
        float[] reordered = GC.AllocateUninitializedArray<float>(values.Length);
        _ = Parallel.For(0, edge * edge, run => MemoryMarshal.Cast<float, Vector3>(values.AsSpan()).AsSpan2D(edge, edge * edge).GetColumn(run % edge * edge + run / edge)
            .CopyTo(MemoryMarshal.Cast<float, Vector3>(reordered.AsSpan(3 * run * edge, 3 * edge))));
        TensorPrimitives.Multiply(reordered, scale, reordered);
        return reordered;
    }

    internal static int TransposedIndex(int index, int edge) {
        (int vertex, int component) = int.DivRem(index, 3);
        (int outer, int other) = int.DivRem(vertex, edge * edge);
        (int middle, int inner) = int.DivRem(other, edge);
        return 3 * ((inner * edge + middle) * edge + outer) + component;
    }

    // --- [TEXT]

    private static LutFormat Text(string key, Func<Memory<char>, Fin<ColorTransform>> parse, Func<ColorTransform, string, Option<Seq<Section>>> render, bool shaped = false)
        => new(key, $".{key}",
            bytes => {
                using StreamReader reader = new(bytes.AsStream());
                using MemoryOwner<char> text = MemoryOwner<char>.Allocate(bytes.Length);
                return parse(text.Memory[..reader.ReadBlock(text.Span)]);
            },
            (table, name, _) => Written(render(table, name.ReplaceLineEndings(" ")), key, static (sections, stream) => Section.Written(sections, (text, token) => stream.WriteAsync(text, token))), shaped);

    internal static string Spaced(Vector3 value) => string.Create(CultureInfo.InvariantCulture, $"{value.X} {value.Y} {value.Z}");

    internal static Option<T> Single<T>(string text) where T : struct, INumberBase<T>
        => T.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out T value) && T.IsFinite(value) ? Some(value) : None;

    internal static Option<float[]> Numbers(ReadOnlySpan<char> text) {
        using SpanOwner<System.Range> tokens = SpanOwner<System.Range>.Allocate((text.Length + 1) / 2);
        float[] values = GC.AllocateUninitializedArray<float>(text.SplitAny(tokens.Span, ReadOnlySpan<char>.Empty, StringSplitOptions.RemoveEmptyEntries));
        Parsed(text, tokens.Span[..values.Length], values);
        return TensorPrimitives.IsFiniteAll(values) ? values : None;
    }

    internal static Option<Vector3> Triple(string text) => Numbers(text).Bind(static values => values is [var r, var g, var b] ? Some(new Vector3(r, g, b)) : None);

    private static Option<(Vector3 Low, Vector3 High)> Interval(string text) => Numbers(text).Bind(static values => values is [var low, var high] ? Some((new Vector3(low), new Vector3(high))) : None);

    private static unsafe void Parsed(ReadOnlySpan<char> text, ReadOnlySpan<System.Range> tokens, Span<float> values) {
        fixed (char* start = text)
            tokens.Into(values, new Number(start));
    }

    private readonly unsafe struct Number(char* text) : IKernel<System.Range, float> {
        public float Invoke(System.Range source)
            => float.TryParse(new ReadOnlySpan<char>(text + source.Start.Value, source.End.Value - source.Start.Value),
                    NumberStyles.Float, CultureInfo.InvariantCulture, out float value)
                ? value
                : float.NaN;
    }

    private sealed record Scan(ReadOnlyMemory<char> Text, System.Range[] Rows, HashMap<string, System.Range> Keywords) {
        public static Fin<Scan> Of(ReadOnlyMemory<char> text, Seq<string> keywords) {
            System.Range[] split = new System.Range[text.Span.CountAny(s_breaks) + 1];
            ArraySegment<System.Range> lines = new(split, 0, text.Span.SplitAny(split, "\r\n", StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries));
            return toSeq(lines.Where(line => !Numeric(text.Span[line]) && text.Span[line][0] is not '#'))
                .FoldM(HashMap<string, System.Range>(), (held, line) => {
                    string word = Word(text.Span[line]).ToString();
                    return (keywords.IsEmpty ? Some(word) : keywords.Find(known => string.Equals(known, word, StringComparison.OrdinalIgnoreCase)))
                        .Filter(key => !held.ContainsKey(key))
                        .ToFin(Fault.Of(ImagingReason.Malformed, word, LineOf(text, line)))
                        .Map(key => held.Add(key, line));
                }).As()
                .Map(stated => new Scan(text, [.. lines.Where(line => Numeric(text.Span[line]))], stated));
        }

        public float[] Row(int row) => Numbers(Text.Span[Rows.ElementAtOrDefault(row)]).IfNone([]);

        public Option<int> Line(int row) => row < Rows.Length ? Some(LineOf(Text, Rows[row])) : None;

        public Fin<Option<T>> Stated<T>(string keyword, Func<string, Option<T>> parse)
            => Keywords.Find(keyword).Traverse(line => {
                ReadOnlySpan<char> stated = Text.Span[line];
                return parse(stated[Word(stated).Length..].TrimStart().ToString()).ToFin(Fault.Of(ImagingReason.Malformed, keyword, LineOf(Text, line)));
            }).As();

        public Fin<float[]> Table(int first, int width, Int128 count)
            => Fault.Unless(count <= System.Array.MaxLength / width && Rows.Length - first == count, ImagingReason.Miscounted, (count, Rows.Length - first))
                .Bind(Fin<float[]> (_) => {
                    float[] values = GC.AllocateUninitializedArray<float>(width * (Rows.Length - first));
                    Parallel.For(first, Rows.Length, row => {
                        Span<System.Range> tokens = stackalloc System.Range[width];
                        ReadOnlySpan<char> line = Text.Span[Rows[row]];
                        tokens[line.SplitAny(tokens, ReadOnlySpan<char>.Empty, StringSplitOptions.RemoveEmptyEntries)..].Clear();
                        Parsed(line, tokens, values.AsSpan((row - first) * width, width));
                    });
                    return TensorPrimitives.IsFiniteAll(values) ? values : Fault.Of(ImagingReason.Malformed, width,
                        Line(first + System.Array.FindIndex(values, static value => !float.IsFinite(value)) / width));
                });

        private static bool Numeric(ReadOnlySpan<char> line) => line[0] is (>= '0' and <= '9') or '.' or '-' or '+' && Word(line)[^1] is (>= '0' and <= '9') or '.';

        private static ReadOnlySpan<char> Word(ReadOnlySpan<char> line) => line[..(line.IndexOfAny(' ', '\t') is var end and >= 0 ? end : line.Length)];

        private static int LineOf(ReadOnlyMemory<char> text, System.Range line) => 1 + text.Span[..line.Start].CountAny(s_breaks) - text.Span[..line.Start].Count("\r\n");
    }

    internal sealed record Section(string Head, int Count, int Width, Func<int, float> Value) {
        private const int ValuesPerBlock = 3 << 10;

        public static IO<Unit> Written(Seq<Section> sections, Func<ReadOnlyMemory<byte>, CancellationToken, ValueTask> write) {
            (Section Section, int First)[] blocks = [.. sections.AsEnumerable().SelectMany(static section =>
                Enumerable.Sequence(0, int.Max(0, section.Count - 1), ValuesPerBlock).Select(first => (section, first)))];
            return Kernels.Ordered(
                blocks.Length,
                (index, text) => {
                    (Section section, int first) = blocks[index];
                    Encoding.UTF8.GetBytes(first is 0 ? section.Head : "", text);
                    Range(first, int.Min(ValuesPerBlock, section.Count - first)).Iter(at => {
                        Span<byte> span = text.GetSpan(32);
                        int written = section.Value(at).TryFormat(span, out int count, default, CultureInfo.InvariantCulture)
                            ? count
                            : throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"{span.Length} bytes hold no text of {section.Value(at)}"));
                        span[written] = (byte)(at % section.Width == section.Width - 1 ? '\n' : ' ');
                        text.Advance(written + 1);
                    });
                },
                async (_, text, token) => {
                    await write(text.WrittenMemory, token).ConfigureAwait(false);
                    return unit;
                });
        }
    }
}
