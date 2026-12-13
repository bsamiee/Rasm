using System.Buffers.Binary;
using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using CommunityToolkit.HighPerformance;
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
    public static readonly LutFormat Cube = Text("cube", ParseCube, RenderCube);
    public static readonly LutFormat Spi1d = Text("spi1d", ParseSpi1d, RenderSpi1d);
    public static readonly LutFormat Spi3d = Text("spi3d", ParseSpi3d, RenderSpi3d);
    public static readonly LutFormat SpiMatrix = Text("spimtx", ParseSpiMatrix, RenderSpiMatrix);
    public static readonly LutFormat Autodesk = Text("3dl", Parse3dl, Render3dl);
    public static readonly LutFormat CineSpace = Text("csp", ParseCsp, RenderCsp);
    public static readonly LutFormat Clf = ProcessList("clf", ctf: false);
    public static readonly LutFormat Ctf = ProcessList("ctf", ctf: true);
    public static readonly LutFormat ColorCorrection = Correction("cc", []);
    public static readonly LutFormat ColorCorrectionCollection = Correction("ccc", ["ColorCorrectionCollection"]);
    public static readonly LutFormat ColorDecisionList = Correction("cdl", ["ColorDecisionList", "ColorDecision"]);
    public static readonly LutFormat Hald = Lookup("hald", static edge => edge.IsPerfectSquare() ? Some(edge * (int)float.Sqrt(edge)) : None, static (tile, _) => tile);
    public static readonly LutFormat KeyShotLookup = Lookup("keyshot-lookup", static edge => Some(edge * edge), static (tile, edge) => (edge * (tile % edge)) + edge - 1 - (tile / edge));
    public static readonly LutFormat DirectDrawSurface = new(Dds, $".{Dds}", Volume, static (_, _, _) => Fault.Of(ImagingReason.Unsupported, Dds));

    private const string Dds = "dds";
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
    private const int IndexedRowWidth = 6;
    private const int IndexedHeaderRows = 2;
    private static readonly (Vector3 Low, Vector3 High) s_unitDomain = (Vector3.Zero, Vector3.One);

    public string Extension { get; }

    public Func<ReadOnlyMemory<byte>, Fin<ColorTransform>> Decode { get; }

    public Func<ColorTransform, string, FileMetadata, Fin<Func<Stream, IO<Unit>>>> Encode { get; }

    public static IO<ColorTransform> Read(string path)
        => IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token)).Bind(bytes => {
            string extension = Path.GetExtension(path);
            return IO.lift(toSeq(Items).Filter(format => string.Equals(format.Extension, extension, StringComparison.OrdinalIgnoreCase)).FoldWhile(
                Fin.Fail<ColorTransform>(Fault.Of(ImagingReason.UnknownFormat, path)),
                (_, format) => format.Decode(bytes),
                static step => step.State.IsFail));
        })
            | @catch(
                static error => error.HasException<IOException>() || error.HasException<UnauthorizedAccessException>(),
                error => IO.fail<ColorTransform>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static Fin<ColorTransform> ParseSpi1d(string text)
        => from scan in Scan.Of(text, [Version, From, Length, Components, "{", "}"])
           from stated in (
                   scan.Stated(Version, static value => value is "1" ? Some(unit) : None),
                   scan.Stated(From, Interval),
                   scan.Stated(Length, Single<int>).Bind(static length => length.ToFin(Fault.Of(ImagingReason.Missing, Length))),
                   scan.Stated(Components, static value => Single<int>(value).Filter(static width => width is 1 or 2 or 3)).Bind(static width => width.ToFin(Fault.Of(ImagingReason.Missing, Components))))
               .Apply(static (_, domain, length, width) => (Domain: domain.IfNone(s_unitDomain), Length: length, Width: width))
               .As()
           from rows in scan.Table(0, stated.Width, stated.Length)
           from table in Curve(stated.Width switch { 3 => rows, 2 => Padded(rows.Span, stated.Length), _ => Interleaved(rows.Span, rows.Span, rows.Span) }, stated.Domain)
           select table;

    private static LutFormat Text(string key, Func<string, Fin<ColorTransform>> parse, Func<ColorTransform, string, Option<string>> render)
        => new(key, $".{key}",
            bytes => {
                using StreamReader reader = new(bytes.AsStream());
                return parse(reader.ReadToEnd());
            },
            (table, name, _) => Written(render(table, name), key, static (text, stream) => IO.liftVAsync(env => stream.WriteAsync(Encoding.UTF8.GetBytes(text), env.Token).ToUnit())));

    private static LutFormat Lookup(string key, Func<int, Option<int>> width, Func<int, int, int> run)
        => new(key, ".png",
            bytes => Try.lift(() => SixLabors.ImageSharp.Image.Load<RgbaVector>(bytes.Span)).Run().MapFail(error => Fault.Of(ImagingReason.Refused, key, inner: error)).Bind(image => {
                using Image<RgbaVector> owned = image;
                return Edge((long)owned.Width * owned.Height).Filter(edge => width(edge) == owned.Width).ToFin(Fault.Of(ImagingReason.UnknownFormat, (owned.Width, owned.Height))).Bind(edge => {
                    float[] samples = GC.AllocateUninitializedArray<float>(3 * owned.Width * owned.Height);
                    Span2D<float> runs = new(samples, edge * edge, 3 * edge);
                    for (int tile = 0; tile < runs.Height; tile++)
                        MemoryMarshal.Cast<RgbaVector, float>(owned.DangerousGetPixelRowMemory(tile * edge / owned.Width).Span.Slice(tile * edge % owned.Width, edge)).AsSpan2D(edge, 4)[.., ..3]
                            .CopyTo(runs.GetRowSpan(run(tile, edge)).AsSpan2D(edge, 3));
                    return Lattice(edge, samples, s_unitDomain);
                });
            }),
            (table, name, metadata) => Written(
                from cube in UnitLattice(table)
                where !cube.Data.ContainsAnyExceptInRange(0f, 1f)
                from extent in width(cube.Size).Bind(columns => PixelExtent.Validated(columns, (int)(Cubed(cube.Size) / columns)).ToOption())
                select Filled(extent, cube, run),
                key,
                (frame, stream) => new ImageFile.Raster(frame, None, Alpha: false, new RasterCodec.Png(Wide: true))
                    .Write(metadata with { Fields = metadata.Fields.AddOrUpdate("Title", name) }, stream)));

    private static Fin<Func<Stream, IO<Unit>>> Written<T>(Option<T> content, string key, Func<T, Stream, IO<Unit>> write)
        => content.ToFin(Fault.Of(ImagingReason.Unsupported, key)).Map<Func<Stream, IO<Unit>>>(held => stream => write(held, stream));

    private static Fin<ColorTransform> ParseCube(string text)
        => from scan in Scan.Of(text, ["TITLE", Lut1DSize, Lut3DSize, DomainMin, DomainMax, Lut1DInputRange, Lut3DInputRange])
           let sized = fun(static (string value) => Numbers<int>(value).Bind(static held => Sized(held, 1)))
           from stated in (scan.Stated(Lut1DSize, sized), scan.Stated(Lut3DSize, sized), scan.Stated(DomainMin, Triple), scan.Stated(DomainMax, Triple), scan.Stated(Lut1DInputRange, Interval), scan.Stated(Lut3DInputRange, Interval))
               .Apply(static (curve, lattice, low, high, curveRange, latticeRange) => (Curve: curve, Lattice: lattice, Domain: (low.IfNone(Vector3.Zero), high.IfNone(Vector3.One)), CurveRange: curveRange, LatticeRange: latticeRange))
               .As()
           from _ in Fault.Unless(stated.Curve.IsSome || stated.Lattice.IsSome, ImagingReason.Missing, (Lut1DSize, Lut3DSize))
           let length = stated.Curve.IfNone(0)
           from rows in scan.Table(0, 3, (Int128)length + Cubed(stated.Lattice.IfNone(0)))
           from steps in (stated.Curve.ToSeq().Map(_ => Curve(rows[..(3 * length)], stated.CurveRange.IfNone(stated.Domain)))
                   + stated.Lattice.ToSeq().Map(size => Lattice(size, rows[(3 * length)..], stated.LatticeRange.IfNone(stated.Domain))))
               .Traverse(static step => step).As()
           select ColorTransform.Of(steps);

    private static Option<string> RenderCube(ColorTransform table, string name)
        => from parts in Parts(table)
           where parts is not These<Lut1D, Lut3D>.Both(var shaper, var cube) || (Uniform(shaper.DomainMinimum, shaper.DomainMaximum) && Uniform(cube.DomainMinimum, cube.DomainMaximum))
           select parts.Match(
               This: curve => Rows(Bounded(new StringBuilder().Append(CultureInfo.InvariantCulture, $"TITLE \"{name}\"\n{Lut1DSize} {curve.Length}\n"), None, curve.DomainMinimum, curve.DomainMaximum), curve.Data, 3),
               That: lattice => Rows(Bounded(new StringBuilder().Append(CultureInfo.InvariantCulture, $"TITLE \"{name}\"\n{Lut3DSize} {lattice.Size}\n"), None, lattice.DomainMinimum, lattice.DomainMaximum), lattice.Data, 3),
               Both: (curve, lattice) => Rows(Rows(
                   Bounded(
                       Bounded(new StringBuilder().Append(CultureInfo.InvariantCulture, $"# {name}\n{Lut1DSize} {curve.Length}\n"), Lut1DInputRange, curve.DomainMinimum, curve.DomainMaximum)
                           .Append(CultureInfo.InvariantCulture, $"{Lut3DSize} {lattice.Size}\n"),
                       Lut3DInputRange, lattice.DomainMinimum, lattice.DomainMaximum),
                   curve.Data, 3), lattice.Data, 3)).ToString();

    private static Option<string> RenderSpi1d(ColorTransform table, string name)
        => from curve in Parts(table).Bind(static parts => parts is These<Lut1D, Lut3D>.This(var held) && Uniform(held.DomainMinimum, held.DomainMaximum) ? Some(held) : None)
           let channels = Seq(0, 1, 2).Map(channel => curve.Channel(channel).ToArray())
           let width = channels.Tail.ForAll(held => held.AsSpan().SequenceEqual(channels[0])) ? 1 : 3
           select Rows(
               new StringBuilder().Append(CultureInfo.InvariantCulture, $"{Version} 1\n{From} {curve.DomainMinimum.X} {curve.DomainMaximum.X}\n{Length} {curve.Length}\n{Components} {width}\n{{\n"),
               width is 1 ? channels[0] : curve.Data,
               width).Append("}\n").ToString();

    private static Fin<ColorTransform> ParseSpi3d(string text)
        => from scan in Scan.Of(text, [SpiLut])
           from header in Fault.Unless(scan.Keywords.ContainsKey(SpiLut), ImagingReason.Missing, SpiLut)
           from size in (scan.Row(0) is [3f, 3f] ? Sized(scan.Row(1), 3) : None).ToFin(Fault.Of(ImagingReason.Malformed, SpiLut, scan.Line(1)))
           from rows in scan.Table(IndexedHeaderRows, IndexedRowWidth, Cubed(size))
           from samples in Placed(rows.Span, size, scan)
           from table in Lattice(size, samples, s_unitDomain)
           select table;

    private static Option<string> RenderSpi3d(ColorTransform table, string name)
        => UnitLattice(table).Map(static lattice => Enumerable.Range(0, lattice.Data.Length / 3).Aggregate(
            new StringBuilder().Append(CultureInfo.InvariantCulture, $"{SpiLut} 1.0\n3 3\n{lattice.Size} {lattice.Size} {lattice.Size}\n"),
            (text, node) => text.Append(CultureInfo.InvariantCulture, $"{node % lattice.Size} {node / lattice.Size % lattice.Size} {node / lattice.Size / lattice.Size} {Spaced(new Vector3(lattice.Data[(3 * node)..]))}\n")).ToString());

    private static Fin<ColorTransform> ParseSpiMatrix(string text)
        => from scan in Scan.Of(text, [])
           from _ in Fault.Unless(scan.Keywords.IsEmpty && scan.Values.Length is 12, ImagingReason.Malformed, scan.Values.Length)
           let matrix = Homogeneous(scan.Values.AsSpan(), 4)
           select (ColorTransform)new ColorTransform.Affine(matrix with { Translation = matrix.Translation / ushort.MaxValue });

    private static Option<string> RenderSpiMatrix(ColorTransform table, string name)
        => from matrix in table.Steps is [ColorTransform.Affine held] ? Some(held.Matrix) : None
           select Rows(new StringBuilder(), Cells(matrix with { Translation = matrix.Translation * ushort.MaxValue }, 4), 4).ToString();

    private static Fin<ColorTransform> Parse3dl(string text)
        => from scan in Scan.Of(text, [])
           from mesh in (scan.Row(0) switch {
               { Length: <= 3 } => Edge(scan.Rows.Count).Map(static edge => (Rows: 0, Size: edge)),
               var ramp when Ramped(ramp) => Some((Rows: 1, Size: ramp.Length)),
               _ => None,
           }).ToFin(Fault.Of(ImagingReason.Malformed, scan.Row(0).Length, scan.Line(0)))
           from rows in scan.Table(mesh.Rows, 3, Cubed(mesh.Size))
           let range = (Low: TensorPrimitives.Min(rows.Span), High: TensorPrimitives.Max(rows.Span))
           from stated in scan.Stated("Mesh", static value => Numbers<int>(value).Bind(static held => held is [_, >= 8 and <= 16 and var output] ? Some(output) : None))
           from bits in (stated | Inferred(range.High)).ToFin(Fault.Of(ImagingReason.Range, range.High))
           from levels in Quantizer.Validated(1 << bits)
           from _ in Fault.Unless(range.Low >= 0f && TensorPrimitives.IsIntegerAll(rows.Span), ImagingReason.Malformed, range.Low)
           from table in Lattice(mesh.Size, Transposed(rows.Span, mesh.Size, 1f / levels.MaxCode), s_unitDomain)
           select table;

    private static Option<string> Render3dl(ColorTransform table, string name)
        => from lattice in UnitLattice(table)
           where lattice.Size > 3 && !lattice.Data.ContainsAnyExceptInRange(0f, 1f)
           from mesh in OutputDepth.UInt10.Levels
           from codes in Seq(OutputDepth.UInt12, OutputDepth.UInt16)
               .Choose(depth => depth.Levels.Map(levels => (depth.Bits, Codes: Quantized(Transposed(lattice.Data, lattice.Size, 1f), levels))))
               .Find(static held => Inferred(TensorPrimitives.Max(held.Codes)) == Some(held.Bits))
           select Rows(Rows(new StringBuilder(), Quantized(Generate.LinearSpacedMap(lattice.Size, 0d, 1d, static value => (float)value), mesh), lattice.Size), codes.Codes, 3).ToString();

    private static Fin<ColorTransform> ParseCsp(string text)
        => from scan in Scan.Of(
            text.IndexOf(MetadataBegin, StringComparison.OrdinalIgnoreCase) is var begin and >= 0 && text.IndexOf(MetadataEnd, begin, StringComparison.OrdinalIgnoreCase) is var end and >= 0
                ? string.Concat(text.AsSpan(0, begin), new string('\n', System.MemoryExtensions.Count(text.AsSpan(begin, end - begin), '\n')), text.AsSpan(end + MetadataEnd.Length))
                : text,
            [CspLut, Csp1D, Csp3D])
           let cube = scan.Keywords.ContainsKey(Csp3D)
           from _ in Fault.Unless(scan.Keywords.ContainsKey(CspLut) && scan.Keywords.ContainsKey(Csp1D) != cube, ImagingReason.Malformed, CspLut)
           from prelut in Prelut(scan)
           from size in Sized(scan.Row(prelut.Next), cube ? 3 : 1).ToFin(Fault.Of(ImagingReason.Malformed, scan.Row(prelut.Next).Length, scan.Line(prelut.Next)))
           from rows in scan.Table(prelut.Next + 1, 3, cube ? Cubed(size) : size)
           let linear = prelut.Channels.ForAll(static channel => channel.Inputs.Length is 2 && channel.Outputs[0] != channel.Outputs[1])
           let reached = fun((float level) => Across(prelut.Channels, held => held.Inputs[0] + ((level - held.Outputs[0]) * (held.Inputs[1] - held.Inputs[0]) / (held.Outputs[1] - held.Outputs[0]))))
           let domain = linear ? (reached(0f), reached(1f)) : s_unitDomain
           from body in cube ? Lattice(size, rows, domain) : Curve(rows, domain)
           from shaper in Some(prelut.Channels.Map(static held => Sampled(held.Inputs, held.Outputs)))
               .Filter(_ => !linear && prelut.Channels.Exists(static held => !held.Inputs.AsSpan().SequenceEqual(held.Outputs)))
               .Traverse(curves => Curve(Interleaved(curves[0], curves[1], curves[2]), (Across(prelut.Channels, static held => held.Inputs[0]), Across(prelut.Channels, static held => held.Inputs[^1]))))
               .As()
           select ColorTransform.Of([.. shaper.ToSeq(), body]);

    private static Option<string> RenderCsp(ColorTransform table, string name)
        => Parts(table).Map(parts => {
            StringBuilder prelut = Seq(0, 1, 2).Map(channel => parts.Match<(float[] Inputs, float[] Outputs)>(
                This: curve => ([curve.DomainMinimum[channel], curve.DomainMaximum[channel]], [0f, 1f]),
                That: lattice => ([lattice.DomainMinimum[channel], lattice.DomainMaximum[channel]], [0f, 1f]),
                Both: (shaper, lattice) => (
                    Generate.LinearSpacedMap(shaper.Length, shaper.DomainMinimum[channel], shaper.DomainMaximum[channel], static value => (float)value),
                    Normalized(shaper.Channel(channel).ToArray(), lattice.DomainMinimum[channel], lattice.DomainMaximum[channel])))).Fold(
                new StringBuilder().Append(CultureInfo.InvariantCulture, $"{CspLut}\n{(parts is These<Lut1D, Lut3D>.This ? Csp1D : Csp3D)}\n\n{MetadataBegin}\n{name}\n{MetadataEnd}\n\n"),
                static (text, held) => Rows(Rows(text.Append(CultureInfo.InvariantCulture, $"{held.Inputs.Length}\n"), held.Inputs, held.Inputs.Length), held.Outputs, held.Outputs.Length));
            StringBuilder Body(Lut3D lattice) => Rows(prelut.Append(CultureInfo.InvariantCulture, $"\n{lattice.Size} {lattice.Size} {lattice.Size}\n"), lattice.Data, 3);
            return parts.Match(This: curve => Rows(prelut.Append(CultureInfo.InvariantCulture, $"\n{curve.Length}\n"), curve.Data, 3), That: Body, Both: (_, lattice) => Body(lattice)).ToString();
        });

    private static Fin<(Seq<(float[] Inputs, float[] Outputs)> Channels, int Next)> Prelut(Scan scan)
        => Seq(0, 1, 2).FoldM((Channels: Seq<(float[] Inputs, float[] Outputs)>(), Next: 0), (held, channel) =>
            (scan.Row(held.Next) switch {
                [0f or 1f] => Some((Inputs: (float[])[0f, 1f], Outputs: (float[])[0f, 1f], Rows: 1)),
                [>= 2f and var count] when scan.Row(held.Next + 1).Length == count && scan.Row(held.Next + 2).Length == count => Some((Inputs: scan.Row(held.Next + 1).ToArray(), Outputs: scan.Row(held.Next + 2).ToArray(), Rows: 3)),
                _ => None,
            })
            .Filter(static stated => stated.Inputs.Zip(stated.Inputs.Skip(1)).All(static pair => pair.Second > pair.First))
            .ToFin(Fault.Of(ImagingReason.Malformed, channel, scan.Line(held.Next)))
            .Map(stated => (held.Channels.Add((stated.Inputs, stated.Outputs)), held.Next + stated.Rows))).As();

    private static float[] Sampled(float[] inputs, float[] outputs) {
        (double[] x, double[] y) = (System.Array.ConvertAll(inputs, static value => (double)value), System.Array.ConvertAll(outputs, static value => (double)value));
        double Secant(int from, int to) => (y[to] - y[from]) / (x[to] - x[from]);
        CubicSpline spline = CubicSpline.InterpolateHermiteSorted(x, y, x.Length is 2 ? [Secant(0, 1), Secant(0, 1)] : [
            (2d * Secant(0, 1)) - Secant(0, 2),
            .. Enumerable.Range(0, x.Length - 2).Select(at => Secant(at, at + 2)),
            (2d * Secant(x.Length - 2, x.Length - 1)) - Secant(x.Length - 3, x.Length - 1),
        ]);
        return Generate.LinearSpacedMap(ushort.MaxValue + 1, x[0], x[^1], value => (float)spline.Interpolate(value));
    }

    private static Option<These<Lut1D, Lut3D>> Parts(ColorTransform table)
        => table.Steps switch {
            [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table: { HalfDomain: false } curve }] => This<Lut1D, Lut3D>(curve),
            [ColorTransform.Cube { Lattice: var lattice }] => That<Lut1D, Lut3D>(lattice),
            [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table: { HalfDomain: false } curve }, ColorTransform.Cube { Lattice: var lattice }] => Both(curve, lattice),
            _ => None,
        };

    private static Fin<float[]> Placed(ReadOnlySpan<float> rows, int size, Scan scan) {
        ReadOnlySpan2D<float> records = rows.AsSpan2D(rows.Length / IndexedRowWidth, IndexedRowWidth);
        float[] samples = GC.AllocateUninitializedArray<float>(3 * records.Height);
        bool[] filled = new bool[records.Height];
        Span2D<float> nodes = new(samples, filled.Length, 3);
        Vector3 limit = new(size - 1);
        for (int row = 0; row < records.Height; row++)
        {
            ReadOnlySpan<float> record = records.GetRowSpan(row);
            Vector3 index = new(record);
            if (Vector3.Clamp(Vector3.Truncate(index), Vector3.Zero, limit) != index || (((((int)index.Z * size) + (int)index.Y) * size) + (int)index.X is var node && filled[node]))
                return Fault.Of(ImagingReason.Malformed, index, scan.Line(row + IndexedHeaderRows));
            filled[node] = true;
            record[3..].CopyTo(nodes.GetRowSpan(node));
        }

        return samples;
    }

    private static PixelFrame Filled(PixelExtent extent, Lut3D cube, Func<int, int, int> run)
        => new(default, extent, extent, block => {
            Span2D<float> texels = block.AsSpan2D(block.Length / 4, 4);
            ReadOnlySpan2D<float> runs = cube.Data.AsSpan2D(cube.Size * cube.Size, 3 * cube.Size);
            texels.GetColumn(3).Fill(1f);
            for (int tile = 0; tile < runs.Height; tile++)
                runs.GetRowSpan(run(tile, cube.Size)).AsSpan2D(cube.Size, 3).CopyTo(texels.Slice(tile * cube.Size, 0, cube.Size, 3));
        });

    private static Fin<ColorTransform> Volume(ReadOnlyMemory<byte> bytes) {
        const int Header = 148;
        return (from _ in Fault.Unless(bytes.Length >= Header && bytes.Span.StartsWith("DDS "u8) && bytes.Span[84..].StartsWith("DX10"u8), ImagingReason.Unsupported, bytes.Length)
                let field = fun((int offset) => BinaryPrimitives.ReadInt32LittleEndian(bytes.Span[offset..]))
                let shape = (Height: field(12), Width: field(16), Depth: field(24), Format: field(128))
                from cubic in Fault.Unless(shape is { Width: > 0, Format: 67 } && shape.Height == shape.Width && shape.Depth == shape.Width && bytes.Length >= Header + (sizeof(uint) * Cubed(shape.Width)), ImagingReason.Unsupported, (bytes.Length, shape.Width, shape.Height, shape.Depth, shape.Format))
                select shape.Width)
            .Bind(width => {
                float[] samples = GC.AllocateUninitializedArray<float>(3 * (int)Cubed(width));
                Span<Vector3> nodes = MemoryMarshal.Cast<float, Vector3>(samples.AsSpan());
                ReadOnlySpan<byte> texels = bytes.Span[Header..];
                for (int node = 0; node < nodes.Length; node++)
                    nodes[node] = BinaryPrimitives.ReadUInt32LittleEndian(texels[(sizeof(uint) * node)..]) switch {
                        var texel => new Vector3(BitHelper.ExtractRange(texel, 0, 9), BitHelper.ExtractRange(texel, 9, 9), BitHelper.ExtractRange(texel, 18, 9)) * float.ScaleB(1f, (int)BitHelper.ExtractRange(texel, 27, 5) - 24),
                    };
                return Lattice(width, samples, s_unitDomain);
            });
    }

    private static bool Ramped(ReadOnlySpan<float> mesh) {
        float[] offsets = Generate.LinearSpacedMap(mesh.Length, 0d, mesh[^1], static value => (float)value);
        TensorPrimitives.Subtract(mesh, offsets, offsets);
        return mesh[^1] >= mesh.Length - 1 && TensorPrimitives.MaxMagnitude(offsets) <= 1f;
    }

    private static float[] Normalized(float[] values, float low, float high) {
        TensorPrimitives.Subtract(values, low, values);
        TensorPrimitives.Divide(values, high - low, values);
        return values;
    }

    private static float[] Quantized(float[] values, Quantizer levels) {
        levels.Coded(values, values);
        return values;
    }

    private static Int128 Cubed(int size) => (Int128)size * size * size;

    private static Option<int> Edge(long count)
        => Some(int.CreateSaturating(double.Round(double.Cbrt(count), MidpointRounding.ToEven))).Filter(edge => edge >= 2 && Cubed(edge) == count);

    private static Option<int> Inferred(float maximum)
        => maximum < 128f ? None : Seq(8, 10, 12).Find(bits => maximum <= (2f * ((1 << bits) - 1)) + 1f) | Some(16);

    private static Option<int> Sized<T>(ReadOnlySpan<T> row, int axes) where T : struct, INumber<T>
        => row is [var size, ..] && row.Length == axes && !row.ContainsAnyExcept(size) && T.IsInteger(size) && size >= T.CreateChecked(2) ? Some(int.CreateSaturating(size)) : None;

    private static float[] Padded(ReadOnlySpan<float> pairs, int length) {
        float[] rows = new float[3 * length];
        pairs.AsSpan2D(length, 2).CopyTo(new Span2D<float>(rows, length, 3)[.., ..2]);
        return rows;
    }

    private static bool Uniform(Vector3 minimum, Vector3 maximum) => minimum == new Vector3(minimum.X) && maximum == new Vector3(maximum.X);

    private static StringBuilder Bounded(StringBuilder text, Option<string> range, Vector3 minimum, Vector3 maximum)
        => (minimum, maximum) == s_unitDomain ? text : range.Match(
            Some: keyword => text.Append(CultureInfo.InvariantCulture, $"{keyword} {minimum.X} {maximum.X}\n"),
            None: () => text.Append(CultureInfo.InvariantCulture, $"{DomainMin} {Spaced(minimum)}\n{DomainMax} {Spaced(maximum)}\n"));

    private static Fin<ColorTransform> Curve(ReadOnlyMemory<float> rows, (Vector3 Low, Vector3 High) domain, bool halfDomain = false, bool hueAdjust = false)
        => Lut1D.From(rows, domain.Low, domain.High, halfDomain).Map(curve => (ColorTransform)new ColorTransform.ChannelCurve(curve, hueAdjust));

    private static Fin<ColorTransform> Lattice(int size, ReadOnlyMemory<float> rows, (Vector3 Low, Vector3 High) domain, LutInterpolation interpolation = LutInterpolation.Tetrahedral)
        => Lut3D.From(size, rows, domain.Low, domain.High).Map(lattice => (ColorTransform)new ColorTransform.Cube(lattice, interpolation));

    private static Option<Lut3D> UnitLattice(ColorTransform table)
        => table.Steps is [ColorTransform.Cube { Lattice: var lattice }] && (lattice.DomainMinimum, lattice.DomainMaximum) == s_unitDomain ? Some(lattice) : None;

    private static Matrix4x4 Homogeneous(ReadOnlySpan<float> values, int columns) {
        Matrix4x4 rows = Matrix4x4.Identity;
        values.AsSpan2D(3, columns).CopyTo(MemoryMarshal.Cast<Matrix4x4, float>(new Span<Matrix4x4>(ref rows)).AsSpan2D(4, 4)[..3, ..columns]);
        return Matrix4x4.Transpose(rows);
    }

    private static float[] Cells(Matrix4x4 matrix, int columns) {
        Matrix4x4 rows = Matrix4x4.Transpose(matrix);
        float[] cells = new float[3 * columns];
        MemoryMarshal.Cast<Matrix4x4, float>(new Span<Matrix4x4>(ref rows)).AsSpan2D(4, 4)[..3, ..columns].CopyTo(new Span2D<float>(cells, 3, columns));
        return cells;
    }

    private static float[] Transposed(ReadOnlySpan<float> values, int edge, float scale) {
        float[] reordered = GC.AllocateUninitializedArray<float>(values.Length);
        new ReadOnlyTensorSpan<float>(values, [edge, edge, edge, 3], [3, 3 * edge, 3 * edge * edge, 1]).FlattenTo(reordered);
        TensorPrimitives.Multiply(reordered, scale, reordered);
        return reordered;
    }

    private static float[] Interleaved(ReadOnlySpan<float> red, ReadOnlySpan<float> green, ReadOnlySpan<float> blue) {
        float[] rows = GC.AllocateUninitializedArray<float>(3 * red.Length);
        Span2D<float> grid = new(rows, red.Length, 3);
        red.CopyTo(grid.GetColumn(0));
        green.CopyTo(grid.GetColumn(1));
        blue.CopyTo(grid.GetColumn(2));
        return rows;
    }

    private static bool Appended<T>(ReadOnlySpan<char> text, List<T> values) where T : struct, INumberBase<T> {
        foreach (System.Range range in text.SplitAny([]))
        {
            ReadOnlySpan<char> token = text[range];
            if (T.TryParse(token, NumberStyles.Float, CultureInfo.InvariantCulture, out T value))
                values.Add(value);
            else if (!token.IsEmpty)
                return false;
        }

        return true;
    }

    private static Option<T[]> Numbers<T>(string text) where T : struct, INumberBase<T> => new List<T>() is var values && Appended(text, values) ? values.ToArray() : None;

    private static Option<T> Single<T>(string text) where T : struct, INumberBase<T>
        => T.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out T value) ? Some(value) : None;

    private static Option<Vector3> Triple(string text) => Numbers<float>(text).Bind(static values => values is [var r, var g, var b] ? Some(new Vector3(r, g, b)) : None);

    private static Option<(Vector3 Low, Vector3 High)> Interval(string text) => Numbers<float>(text).Bind(static values => values is [var low, var high] ? Some((new Vector3(low), new Vector3(high))) : None);

    private static string Spaced(Vector3 value) => string.Create(CultureInfo.InvariantCulture, $"{value.X} {value.Y} {value.Z}");

    private static StringBuilder Rows<T>(StringBuilder text, ReadOnlySpan<T> values, int width) where T : INumberBase<T> {
        for (int at = 0; at < values.Length; at++)
            text.Append(CultureInfo.InvariantCulture, $"{values[at]}{(at % width == width - 1 ? '\n' : ' ')}");
        return text;
    }

    private sealed record Scan(HashMap<string, (string Value, int Line)> Keywords, ImmutableArray<float> Values, Seq<(int Start, int End, int Line)> Rows) {
        public static Fin<Scan> Of(string text, Seq<string> keywords) {
            Dictionary<string, (string Value, int Line)> stated = [with(StringComparer.Ordinal)];
            (List<float> values, List<(int Start, int End, int Line)> rows, int number) = ([], [], 0);
            Span<System.Range> split = stackalloc System.Range[2];
            foreach (ReadOnlySpan<char> raw in text.AsSpan().EnumerateLines())
            {
                ReadOnlySpan<char> line = raw.Trim();
                (int start, number) = (values.Count, number + 1);
                if (line is [] or ['#', ..])
                    continue;
                if (Appended(line, values))
                {
                    rows.Add((start, values.Count, number));
                    continue;
                }

                values.RemoveRange(start, values.Count - start);
                int fields = line.SplitAny(split, ReadOnlySpan<char>.Empty, StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries);
                string word = line[split[0]].ToString();
                string? key = keywords.IsEmpty ? word : keywords.Find(known => string.Equals(known, word, StringComparison.OrdinalIgnoreCase)).Fold<string?>(state: null, static (_, name) => name);
                if (key is null || !stated.TryAdd(key, (fields is 2 ? line[split[1]].ToString() : "", number)))
                    return Fault.Of(ImagingReason.Malformed, word, number);
            }

            return new Scan(toHashMap(stated.Select(static field => (field.Key, field.Value))), [.. values], toSeq(rows));
        }

        public ReadOnlySpan<float> Row(int row) => row < Rows.Count ? Values.AsSpan()[Rows[row].Start..Rows[row].End] : [];

        public Option<int> Line(int row) => Rows.At(row).Map(static held => held.Line);

        public Fin<Option<T>> Stated<T>(string keyword, Func<string, Option<T>> parse)
            => Keywords.Find(keyword).Traverse(held => parse(held.Value).ToFin(Fault.Of(ImagingReason.Malformed, keyword, held.Line))).As();

        public Fin<ReadOnlyMemory<float>> Table(int first, int width, Int128 count)
            => from counted in Fault.Unless(Rows.Count - first == count, ImagingReason.Miscounted, (count, Rows.Count - first))
               from _ in Rows.Skip(first).Find(row => row.End - row.Start != width).Match(Some: row => Fault.Of(ImagingReason.Malformed, width, row.Line), None: static () => Fin.Succ(unit))
               select Values.AsMemory()[(Values.Length - (int)(width * count))..];
    }
}
