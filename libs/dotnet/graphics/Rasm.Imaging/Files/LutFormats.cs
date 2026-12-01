using System.Buffers;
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
    public static readonly LutFormat Spi1d = Text("spi1d", static text => ParseSpi1d(text).Map<ColorTransform>(static curve => new ColorTransform.ChannelCurve(curve)), RenderSpi1d);
    public static readonly LutFormat Spi3d = Text("spi3d", ParseSpi3d, RenderSpi3d);
    public static readonly LutFormat SpiMatrix = Text("spimtx", ParseSpiMatrix, RenderSpiMatrix);
    public static readonly LutFormat Autodesk = Text("3dl", Parse3dl, Render3dl);
    public static readonly LutFormat CineSpace = Text("csp", ParseCsp, RenderCsp);
    public static readonly LutFormat Clf = ProcessList("clf", ctf: false);
    public static readonly LutFormat Ctf = ProcessList("ctf", ctf: true);
    public static readonly LutFormat ColorCorrection = Correction("cc", []);
    public static readonly LutFormat ColorCorrectionCollection = Correction("ccc", ["ColorCorrectionCollection"]);
    public static readonly LutFormat ColorDecisionList = Correction("cdl", ["ColorDecisionList", "ColorDecision"]);
    public static readonly LutFormat Hald = Lookup("hald",
        static edge => (int)float.Round(float.Sqrt(edge), MidpointRounding.ToEven) is var level && level * level == edge ? Some(level * level * level) : None,
        static (row, run, runs, edge) => ((row * runs) + run) * edge);
    public static readonly LutFormat KeyShotLookup = Lookup("keyshot-lookup", static edge => Some(edge * edge), static (row, run, _, edge) => (edge * (edge - 1 - row)) + (edge * edge * run));
    public static readonly LutFormat DirectDrawSurface = new(Dds, $".{Dds}", Volume, static (_, _, _) => Fault.Of(ImagingReason.Unsupported, Dds));

    private static readonly SearchValues<char> Blanks = SearchValues.Create(" \t\r\n");

    private const string Dds = "dds";
    private const int Codes = ushort.MaxValue + 1;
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
    private static readonly (Vector3 Low, Vector3 High) UnitDomain = (Vector3.Zero, Vector3.One);

    public string Extension { get; }

    public Func<ReadOnlyMemory<byte>, Fin<ColorTransform>> Decode { get; }

    public Func<ColorTransform, string, FileMetadata, Fin<Func<Stream, IO<Unit>>>> Encode { get; }

    public static IO<ColorTransform> Read(string path) =>
        (from bytes in IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token))
         from table in IO.lift(toSeq(Items).Filter(format => string.Equals(format.Extension, Path.GetExtension(path), StringComparison.OrdinalIgnoreCase)).Fold(
             Fin.Fail<ColorTransform>(Fault.Of(ImagingReason.UnknownFormat, path)),
             (held, format) => held.BindFail(_ => format.Decode(bytes))))
         select table)
            | @catch(
                static error => error.HasException<IOException>() || error.HasException<UnauthorizedAccessException>(),
                error => IO.fail<ColorTransform>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static Fin<Lut1D> ParseSpi1d(string text) =>
        from scan in Scan.Of(text, [Version, From, Length, Components, "{", "}"])
        from stated in (scan.Stated(Version, static value => value is "1" ? Some(unit) : None), scan.Stated(From, Interval), scan.Stated(Length, Single<int>), scan.Stated(Components, static value => Single<int>(value).Filter(static width => width is 1 or 2 or 3)))
            .Apply(static (_, domain, length, width) => (Domain: domain.IfNone(UnitDomain), Length: length, Width: width))
            .As()
        from shape in (stated.Length.ToFin(Fault.Of(ImagingReason.Missing, Length)), stated.Width.ToFin(Fault.Of(ImagingReason.Missing, Components)))
            .Apply(static (length, width) => (Length: length, Width: width)).As()
        from rows in scan.Table(0, shape.Width, shape.Length)
        from table in Lut1D.From(shape.Width switch { 3 => rows, 2 => Padded(rows.Span, shape.Length), _ => Interleaved(rows.Span, rows.Span, rows.Span) }, stated.Domain.Low, stated.Domain.High)
        select table;

    private static LutFormat Text(string key, Func<string, Fin<ColorTransform>> parse, Func<ColorTransform, string, Option<string>> render) =>
        new(key, $".{key}",
            bytes => {
                using StreamReader reader = new(bytes.AsStream());
                return parse(reader.ReadToEnd());
            },
            (table, name, _) => Written(render(table, name), key, static (text, stream) => IO.liftAsync(async env => {
                await stream.WriteAsync(Encoding.UTF8.GetBytes(text), env.Token).ConfigureAwait(false);
                return unit;
            })));

    private static LutFormat Lookup(string key, Func<int, Option<int>> width, Func<int, int, int, int, int> start) =>
        new(key, ".png",
            bytes => Try.lift(() => SixLabors.ImageSharp.Image.Load<RgbaVector>(bytes.Span)).Run().MapFail(error => Fault.Of(ImagingReason.Refused, key, inner: error)).Bind(image => {
                using Image<RgbaVector> owned = image;
                int edge = int.CreateSaturating(double.Round(double.Cbrt((double)owned.Width * owned.Height), MidpointRounding.ToEven));
                if (Cubed(edge) != (long)owned.Width * owned.Height || width(edge) != owned.Width)
                    return Fault.Of(ImagingReason.UnknownFormat, (owned.Width, owned.Height));
                float[] samples = GC.AllocateUninitializedArray<float>(3 * owned.Width * owned.Height);
                int runs = owned.Width / edge;
                for (int row = 0; row < owned.Height; row++)
                    for (int run = 0; run < runs; run++)
                        MemoryMarshal.Cast<RgbaVector, float>(owned.DangerousGetPixelRowMemory(row).Span.Slice(run * edge, edge)).AsSpan2D(edge, 4)[.., ..3]
                            .CopyTo(samples.AsSpan(3 * start(row, run, runs, edge), 3 * edge).AsSpan2D(edge, 3));
                return Lattice(edge, samples, UnitDomain);
            }),
            (table, name, metadata) => Written(
                from cube in table.Steps is [ColorTransform.Cube held] && Coded(held.Lattice) ? Some(held.Lattice) : None
                from extent in width(cube.Size).Bind(columns => PixelExtent.Validated(columns, (int)(Cubed(cube.Size) / columns)).ToOption())
                select Filled(extent, cube, start),
                key,
                (frame, stream) => new ImageFile.Raster(frame, None, Alpha: false, new RasterCodec.Png(Wide: true))
                    .Write(metadata with { Fields = metadata.Fields.AddOrUpdate("Title", name) }, stream)));

    private static Fin<Func<Stream, IO<Unit>>> Written<T>(Option<T> content, string key, Func<T, Stream, IO<Unit>> write) =>
        content.ToFin(Fault.Of(ImagingReason.Unsupported, key)).Map<Func<Stream, IO<Unit>>>(held => stream => write(held, stream));

    private static Fin<ColorTransform> ParseCube(string text) =>
        from scan in Scan.Of(text, ["TITLE", Lut1DSize, Lut3DSize, DomainMin, DomainMax, Lut1DInputRange, Lut3DInputRange])
        from stated in (scan.Stated(Lut1DSize, Sized), scan.Stated(Lut3DSize, Sized), scan.Stated(DomainMin, Triple), scan.Stated(DomainMax, Triple), scan.Stated(Lut1DInputRange, Interval), scan.Stated(Lut3DInputRange, Interval))
            .Apply(static (curve, lattice, low, high, curveRange, latticeRange) => (Curve: curve, Lattice: lattice, Domain: (low.IfNone(Vector3.Zero), high.IfNone(Vector3.One)), CurveRange: curveRange, LatticeRange: latticeRange))
            .As()
        from _ in Fault.Unless(stated.Curve.IsSome || stated.Lattice.IsSome, ImagingReason.Missing, (Lut1DSize, Lut3DSize))
        let length = stated.Curve.IfNone(0)
        from rows in scan.Table(0, 3, (Int128)length + Cubed(stated.Lattice.IfNone(0)))
        from steps in (stated.Curve.ToSeq().Map(_ => Curve(rows[..(3 * length)], stated.CurveRange.IfNone(stated.Domain)))
                + stated.Lattice.ToSeq().Map(size => Lattice(size, rows[(3 * length)..], stated.LatticeRange.IfNone(stated.Domain))))
            .Traverse(static step => step).As()
        select ColorTransform.Of(steps);

    private static Option<string> RenderCube(ColorTransform table, string name) =>
        Parts(table).Bind(parts => {
            bool shaped = parts.Curve.IsSome && parts.Lattice.IsSome;
            if (shaped && !(parts.Curve.ForAll(static curve => Uniform(curve.DomainMinimum, curve.DomainMaximum)) && parts.Lattice.ForAll(static lattice => Uniform(lattice.DomainMinimum, lattice.DomainMaximum))))
                return Option<string>.None;
            StringBuilder text = new StringBuilder().Append(CultureInfo.InvariantCulture, shaped ? $"# {name}\n" : $"TITLE \"{name}\"\n");
            foreach (Lut1D curve in parts.Curve.ToSpan())
                text = Bounded(text.Append(CultureInfo.InvariantCulture, $"{Lut1DSize} {curve.Length}\n"), shaped ? Lut1DInputRange : None, curve.DomainMinimum, curve.DomainMaximum);
            foreach (Lut3D lattice in parts.Lattice.ToSpan())
                text = Bounded(text.Append(CultureInfo.InvariantCulture, $"{Lut3DSize} {lattice.Size}\n"), shaped ? Lut3DInputRange : None, lattice.DomainMinimum, lattice.DomainMaximum);
            foreach (Lut1D curve in parts.Curve.ToSpan())
                text = Rows(text, Interleaved(curve.Channel(0), curve.Channel(1), curve.Channel(2)), 3);
            foreach (Lut3D lattice in parts.Lattice.ToSpan())
                text = Rows(text, lattice.Data, 3);
            return text.ToString();
        });

    private static Option<string> RenderSpi1d(ColorTransform table, string name) =>
        from parts in Parts(table)
        where parts.Lattice.IsNone
        from curve in parts.Curve
        where Uniform(curve.DomainMinimum, curve.DomainMaximum)
        let width = curve.Channel(0).SequenceEqual(curve.Channel(1)) && curve.Channel(1).SequenceEqual(curve.Channel(2)) ? 1 : 3
        select Rows(
            new StringBuilder().Append(CultureInfo.InvariantCulture, $"{Version} 1\n{From} {curve.DomainMinimum.X} {curve.DomainMaximum.X}\n{Length} {curve.Length}\n{Components} {width}\n{{\n"),
            width is 1 ? curve.Channel(0) : Interleaved(curve.Channel(0), curve.Channel(1), curve.Channel(2)),
            width).Append("}\n").ToString();

    private static Fin<ColorTransform> ParseSpi3d(string text) =>
        from scan in Scan.Of(text, [SpiLut])
        from header in Fault.Unless(scan.Keywords.ContainsKey(SpiLut), ImagingReason.Missing, SpiLut)
        from size in (scan.Row(0) is [3f, 3f] && scan.Row(1) is [var red, var green, var blue] && red == green && green == blue && float.IsInteger(red) && red >= 2f ? Some(int.CreateSaturating(red)) : None)
            .ToFin(Fault.Of(ImagingReason.Malformed, SpiLut, scan.Line(1)))
        from _ in scan.Table(2, 6, Cubed(size))
        from samples in Placed(scan, size)
        from table in Lattice(size, samples, UnitDomain)
        select table;

    private static Option<string> RenderSpi3d(ColorTransform table, string name) =>
        from lattice in table.Steps is [ColorTransform.Cube { Lattice: var held }] && (held.DomainMinimum, held.DomainMaximum) == UnitDomain ? Some(held) : None
        select Indexed(new StringBuilder().Append(CultureInfo.InvariantCulture, $"{SpiLut} 1.0\n3 3\n{lattice.Size} {lattice.Size} {lattice.Size}\n"), lattice).ToString();

    private static Fin<ColorTransform> ParseSpiMatrix(string text) =>
        from scan in Scan.Of(text, [])
        from _ in Fault.Unless(scan.Keywords.IsEmpty && scan.Values.Length is 12, ImagingReason.Malformed, scan.Values.Length)
        let matrix = Homogeneous(scan.Values.AsSpan(), 4)
        select (ColorTransform)new ColorTransform.Affine(matrix with { Translation = matrix.Translation / ushort.MaxValue });

    private static Option<string> RenderSpiMatrix(ColorTransform table, string name) =>
        from matrix in table.Steps is [ColorTransform.Affine held] ? Some(held.Matrix) : None
        select Rows(new StringBuilder(), Cells(matrix with { Translation = matrix.Translation * ushort.MaxValue }, 4), 4).ToString();

    private static Fin<ColorTransform> Parse3dl(string text) =>
        from scan in Scan.Of(text, [])
        let meshed = scan.Row(0).Length > 3
        from size in (meshed ? Some(scan.Row(0).Length).Filter(_ => Ramped(scan.Row(0))) : Edge(scan.Rows.Count)).ToFin(Fault.Of(ImagingReason.Malformed, scan.Row(0).Length, scan.Line(0)))
        from rows in scan.Table(meshed ? 1 : 0, 3, Cubed(size))
        from stated in scan.Stated("Mesh", static value => Numbers<int>(value).Bind(static held => held is [_, >= 8 and <= 16 and var output] ? Some(output) : None))
        from bits in (stated | Inferred(TensorPrimitives.Max(rows.Span))).ToFin(Fault.Of(ImagingReason.Range, TensorPrimitives.Max(rows.Span)))
        from levels in Quantizer.Validated(1 << bits)
        from _ in Fault.Unless(TensorPrimitives.IsIntegerAll(rows.Span) && TensorPrimitives.Min(rows.Span) >= 0f, ImagingReason.Malformed, TensorPrimitives.Min(rows.Span))
        from table in Lattice(size, Transposed(rows.Span, size, 1f / levels.MaxCode), UnitDomain)
        select table;

    private static Option<string> Render3dl(ColorTransform table, string name) =>
        from lattice in table.Steps is [ColorTransform.Cube { Lattice: var held }] && Coded(held) && held.Size > 3 ? Some(held) : None
        from mesh in OutputDepth.UInt10.Levels
        from codes in Seq(OutputDepth.UInt12, OutputDepth.UInt16)
            .Choose(depth => depth.Levels.Map(levels => (depth.Bits, Codes: Quantized(Transposed(lattice.Data, lattice.Size, 1f), levels))))
            .Find(static held => Inferred(TensorPrimitives.Max(held.Codes)) == Some(held.Bits))
        select Rows(Rows(new StringBuilder(), Quantized(Ramp(lattice.Size, 0f, 1f), mesh), lattice.Size), codes.Codes, 3).ToString();

    private static Fin<ColorTransform> ParseCsp(string text) =>
        from scan in Scan.Of(Unmarked(text), [CspLut, Csp1D, Csp3D])
        let cube = scan.Keywords.ContainsKey(Csp3D)
        from _ in Fault.Unless(scan.Keywords.ContainsKey(CspLut) && scan.Keywords.ContainsKey(Csp1D) != cube, ImagingReason.Malformed, CspLut)
        from prelut in Prelut(scan)
        from shape in (cube
                ? scan.Row(prelut.Next) is [var red, var green, var blue] && red == green && green == blue && float.IsInteger(red) && red >= 2f ? Some((Edge: int.CreateSaturating(red), Count: Cubed(int.CreateSaturating(red)))) : None
                : scan.Row(prelut.Next) is [var count] && float.IsInteger(count) && count >= 2f ? Some((Edge: 0, Count: (Int128)int.CreateSaturating(count))) : None)
            .ToFin(Fault.Of(ImagingReason.Malformed, scan.Row(prelut.Next).Length, scan.Line(prelut.Next)))
        from rows in scan.Table(prelut.Next + 1, 3, shape.Count)
        let linear = prelut.Channels.ForAll(static channel => channel.Inputs.Length is 2 && channel.Outputs[0] != channel.Outputs[1])
        let domain = linear
            ? (Across(prelut.Channels, static held => held.Inputs[0] - (held.Outputs[0] * (held.Inputs[1] - held.Inputs[0]) / (held.Outputs[1] - held.Outputs[0]))),
               Across(prelut.Channels, static held => held.Inputs[0] + ((1f - held.Outputs[0]) * (held.Inputs[1] - held.Inputs[0]) / (held.Outputs[1] - held.Outputs[0]))))
            : UnitDomain
        from body in cube ? Lattice(shape.Edge, rows, domain) : Curve(rows, domain)
        from shaper in linear || prelut.Channels.ForAll(static held => held.Inputs.AsSpan().SequenceEqual(held.Outputs)) ? Fin.Succ(Option<ColorTransform>.None) : Splined(prelut.Channels).Map(Some)
        select ColorTransform.Of([.. shaper.ToSeq(), body]);

    private static Option<string> RenderCsp(ColorTransform table, string name) =>
        Parts(table).Map(parts => {
            StringBuilder text = new StringBuilder().Append(CultureInfo.InvariantCulture, $"{CspLut}\n{(parts.Lattice.IsSome ? Csp3D : Csp1D)}\n\n{MetadataBegin}\n{name}\n{MetadataEnd}\n\n");
            (Vector3 low, Vector3 high) = parts.Lattice.Match(static lattice => (lattice.DomainMinimum, lattice.DomainMaximum), static () => UnitDomain);
            for (int channel = 0; channel < 3; channel++) {
                (float[] inputs, float[] outputs) = (parts.Curve.Case, parts.Lattice.IsSome) switch {
                    (Lut1D shaper, true) => (Ramp(shaper.Length, shaper.DomainMinimum[channel], shaper.DomainMaximum[channel]), Normalized(shaper.Channel(channel), low[channel], high[channel])),
                    (Lut1D curve, false) => ([curve.DomainMinimum[channel], curve.DomainMaximum[channel]], [0f, 1f]),
                    _ => ([low[channel], high[channel]], [0f, 1f]),
                };
                text = Rows(Rows(text.Append(CultureInfo.InvariantCulture, $"{inputs.Length}\n"), inputs, inputs.Length), outputs, outputs.Length);
            }
            foreach (Lut3D lattice in parts.Lattice.ToSpan())
                text = Rows(text.Append(CultureInfo.InvariantCulture, $"\n{lattice.Size} {lattice.Size} {lattice.Size}\n"), lattice.Data, 3);
            foreach (Lut1D curve in parts.Lattice.IsNone ? parts.Curve.ToSpan() : [])
                text = Rows(text.Append(CultureInfo.InvariantCulture, $"\n{curve.Length}\n"), Interleaved(curve.Channel(0), curve.Channel(1), curve.Channel(2)), 3);
            return text.ToString();
        });

    private static Fin<(Seq<(float[] Inputs, float[] Outputs)> Channels, int Next)> Prelut(Scan scan) {
        (Seq<(float[] Inputs, float[] Outputs)> channels, int next) = ([], 0);
        for (int channel = 0; channel < 3; channel++) {
            int count = scan.Row(next) is [var stated] && float.IsInteger(stated) && stated >= 0f ? int.CreateSaturating(stated) : -1;
            (float[] inputs, float[] outputs) = count < 2 ? ([0f, 1f], [0f, 1f]) : (scan.Row(next + 1).ToArray(), scan.Row(next + 2).ToArray());
            if (count < 0 || (count >= 2 && (inputs.Length != count || outputs.Length != count)) || !inputs.Zip(inputs.Skip(1)).All(static pair => pair.Second > pair.First))
                return Fault.Of(ImagingReason.Malformed, channel, scan.Line(next));
            (channels, next) = (channels.Add((inputs, outputs)), next + (count < 2 ? 1 : 3));
        }
        return (channels, next);
    }

    private static Fin<ColorTransform> Splined(Seq<(float[] Inputs, float[] Outputs)> channels) {
        float[][] curves = [.. channels.Map(static held => Sampled(held.Inputs, held.Outputs))];
        return Lut1D.From(Interleaved(curves[0], curves[1], curves[2]), Across(channels, static held => held.Inputs[0]), Across(channels, static held => held.Inputs[^1]))
            .Map(static curve => (ColorTransform)new ColorTransform.ChannelCurve(curve));
    }

    private static float[] Sampled(float[] inputs, float[] outputs) {
        (double[] x, double[] y) = (System.Array.ConvertAll(inputs, static value => (double)value), System.Array.ConvertAll(outputs, static value => (double)value));
        double[] slopes = new double[x.Length];
        for (int at = 1; at < x.Length - 1; at++)
            slopes[at] = (y[at + 1] - y[at - 1]) / (x[at + 1] - x[at - 1]);
        (double first, double last) = ((y[1] - y[0]) / (x[1] - x[0]), (y[^1] - y[^2]) / (x[^1] - x[^2]));
        (slopes[0], slopes[^1]) = x.Length is 2 ? (first, last) : ((2d * first) - slopes[1], (2d * last) - slopes[^2]);
        CubicSpline spline = CubicSpline.InterpolateHermiteSorted(x, y, slopes);
        return Generate.LinearSpacedMap(Codes, x[0], x[^1], value => (float)spline.Interpolate(value));
    }

    private static Option<(Option<Lut1D> Curve, Option<Lut3D> Lattice)> Parts(ColorTransform table) =>
        table.Steps switch {
            [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table.HalfDomain: false } curve] => Some((Some(curve.Table), Option<Lut3D>.None)),
            [ColorTransform.Cube cube] => Some((Option<Lut1D>.None, Some(cube.Lattice))),
            [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table.HalfDomain: false } curve, ColorTransform.Cube cube] => Some((Some(curve.Table), Some(cube.Lattice))),
            _ => None,
        };

    private static Fin<float[]> Placed(Scan scan, int size) {
        float[] samples = GC.AllocateUninitializedArray<float>(3 * (int)Cubed(size));
        bool[] filled = new bool[samples.Length / 3];
        Span2D<float> nodes = new(samples, filled.Length, 3);
        for (int row = 2; row < scan.Rows.Count; row++) {
            Vector3 index = new(scan.Row(row)[..3]);
            if (Vector3.Truncate(index) != index || Vector3.AnyWhereAllBitsSet(Vector3.LessThan(index, Vector3.Zero) | Vector3.GreaterThan(index, new Vector3(size - 1))))
                return Fault.Of(ImagingReason.Malformed, index, scan.Line(row));
            int node = (((((int)index.Z * size) + (int)index.Y) * size) + (int)index.X);
            if (filled[node])
                return Fault.Of(ImagingReason.Malformed, index, scan.Line(row));
            filled[node] = true;
            scan.Row(row)[3..].CopyTo(nodes.GetRowSpan(node));
        }
        return samples;
    }

    private static StringBuilder Indexed(StringBuilder text, Lut3D lattice) {
        (int edge, int node) = (lattice.Size, 0);
        ReadOnlySpan2D<float> samples = lattice.Data.AsSpan2D(edge * edge * edge, 3);
        for (int blue = 0; blue < edge; blue++)
            for (int green = 0; green < edge; green++)
                for (int red = 0; red < edge; red++, node++)
                    text = text.Append(CultureInfo.InvariantCulture, $"{red} {green} {blue} {Spaced(new Vector3(samples.GetRowSpan(node)))}\n");
        return text;
    }

    private static PixelFrame Filled(PixelExtent extent, Lut3D cube, Func<int, int, int, int, int> start) =>
        new(default, extent, extent, block => {
            Span2D<float> texels = block.AsSpan2D(block.Length / 4, 4);
            (int edge, int runs) = (cube.Size, extent.Width / cube.Size);
            texels.GetColumn(3).Fill(1f);
            for (int row = 0; row < extent.Height; row++)
                for (int run = 0; run < runs; run++)
                    cube.Data.Slice(3 * start(row, run, runs, edge), 3 * edge).AsSpan2D(edge, 3).CopyTo(texels.Slice((row * extent.Width) + (run * edge), 0, edge, 3));
        });

    private static Fin<ColorTransform> Volume(ReadOnlyMemory<byte> bytes) {
        const int header = 148;
        const uint sharedExponent = 67;
        ReadOnlySpan<byte> file = bytes.Span;
        (int height, int width, int depth, uint format) = file.Length < header || !file.StartsWith("DDS "u8) || !file[84..].StartsWith("DX10"u8)
            ? (0, 0, 0, 0u)
            : (BinaryPrimitives.ReadInt32LittleEndian(file[12..]), BinaryPrimitives.ReadInt32LittleEndian(file[16..]), BinaryPrimitives.ReadInt32LittleEndian(file[24..]), BinaryPrimitives.ReadUInt32LittleEndian(file[128..]));
        return Fault.Unless(width > 0 && width == height && width == depth && format is sharedExponent && file.Length >= header + (sizeof(uint) * Cubed(width)), ImagingReason.Unsupported, (file.Length, width, height, depth, format))
            .Bind(_ => {
                float[] samples = GC.AllocateUninitializedArray<float>(3 * (int)Cubed(width));
                Span<Vector3> nodes = MemoryMarshal.Cast<float, Vector3>(samples.AsSpan());
                ReadOnlySpan<byte> texels = bytes.Span[header..];
                for (int node = 0; node < nodes.Length; node++)
                    nodes[node] = BinaryPrimitives.ReadUInt32LittleEndian(texels[(sizeof(uint) * node)..]) switch {
                        var texel => new Vector3(BitHelper.ExtractRange(texel, 0, 9), BitHelper.ExtractRange(texel, 9, 9), BitHelper.ExtractRange(texel, 18, 9)) * float.ScaleB(1f, (int)BitHelper.ExtractRange(texel, 27, 5) - 24),
                    };
                return Lattice(width, samples, UnitDomain);
            });
    }

    private static bool Ramped(ReadOnlySpan<float> mesh) {
        bool ramped = mesh.Length > 3 && mesh[^1] >= mesh.Length - 1;
        for (int at = 0; ramped && at < mesh.Length; at++)
            ramped = float.Abs(mesh[at] - (at * mesh[^1] / (mesh.Length - 1))) <= 1f;
        return ramped;
    }

    private static string Unmarked(string text) =>
        text.IndexOf(MetadataBegin, StringComparison.OrdinalIgnoreCase) is var begin and >= 0 && text.IndexOf(MetadataEnd, begin, StringComparison.OrdinalIgnoreCase) is var end and >= 0
            ? string.Concat(text.AsSpan(0, begin), new string('\n', System.MemoryExtensions.Count(text.AsSpan(begin, end - begin), '\n')), text.AsSpan(end + MetadataEnd.Length))
            : text;

    private static float[] Ramp(int length, float low, float high) {
        float[] positions = GC.AllocateUninitializedArray<float>(length);
        for (int entry = 0; entry < length; entry++)
            positions[entry] = float.Lerp(low, high, (float)entry / (length - 1));
        return positions;
    }

    private static float[] Normalized(ReadOnlySpan<float> values, float low, float high) {
        float[] normalized = GC.AllocateUninitializedArray<float>(values.Length);
        TensorPrimitives.Subtract(values, low, normalized);
        TensorPrimitives.Divide(normalized, high - low, normalized);
        return normalized;
    }

    private static float[] Quantized(float[] values, Quantizer levels) {
        levels.Coded(values, values);
        return values;
    }

    private static Int128 Cubed(int size) => (Int128)size * size * size;

    private static Option<int> Edge(long count) =>
        Some(int.CreateSaturating(double.Round(double.Cbrt(count), MidpointRounding.ToEven))).Filter(edge => edge >= 2 && Cubed(edge) == count);

    private static Option<int> Inferred(float maximum) =>
        maximum < 128f ? None : Seq(8, 10, 12).Find(bits => maximum <= (2f * ((1 << bits) - 1)) + 1f) | Some(16);

    private static Option<int> Sized(string text) => Single<int>(text).Filter(static size => size >= 2);

    private static float[] Padded(ReadOnlySpan<float> pairs, int length) {
        float[] rows = new float[3 * length];
        pairs.AsSpan2D(length, 2).CopyTo(new Span2D<float>(rows, length, 3)[.., ..2]);
        return rows;
    }

    private static bool Uniform(Vector3 minimum, Vector3 maximum) => minimum == new Vector3(minimum.X) && maximum == new Vector3(maximum.X);

    private static StringBuilder Bounded(StringBuilder text, Option<string> range, Vector3 minimum, Vector3 maximum) =>
        (minimum, maximum) == UnitDomain ? text : range.Match(
            Some: keyword => text.Append(CultureInfo.InvariantCulture, $"{keyword} {minimum.X} {maximum.X}\n"),
            None: () => text.Append(CultureInfo.InvariantCulture, $"{DomainMin} {Spaced(minimum)}\n{DomainMax} {Spaced(maximum)}\n"));

    private static Fin<ColorTransform> Curve(ReadOnlyMemory<float> rows, (Vector3 Low, Vector3 High) domain, bool halfDomain = false, bool hueAdjust = false) =>
        Lut1D.From(rows, domain.Low, domain.High, halfDomain).Map(curve => (ColorTransform)new ColorTransform.ChannelCurve(curve, hueAdjust));

    private static Fin<ColorTransform> Lattice(int size, ReadOnlyMemory<float> rows, (Vector3 Low, Vector3 High) domain, LutInterpolation interpolation = LutInterpolation.Tetrahedral) =>
        Lut3D.From(size, rows, domain.Low, domain.High).Map(lattice => (ColorTransform)new ColorTransform.Cube(lattice, interpolation));

    private static bool Coded(Lut3D lattice) => (lattice.DomainMinimum, lattice.DomainMaximum) == UnitDomain && !lattice.Data.ContainsAnyExceptInRange(0f, 1f);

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
        ReadOnlySpan2D<float> source = values.AsSpan2D(values.Length / 3, 3);
        Span2D<float> target = new(reordered, values.Length / 3, 3);
        for (int blue = 0; blue < edge; blue++)
            for (int green = 0; green < edge; green++)
                for (int red = 0; red < edge; red++)
                    source.GetRowSpan((((red * edge) + green) * edge) + blue).CopyTo(target.GetRowSpan((((blue * edge) + green) * edge) + red));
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
        foreach (System.Range token in text.SplitAny(Blanks)) {
            if (text[token].IsEmpty)
                continue;
            if (!T.TryParse(text[token], NumberStyles.Float, CultureInfo.InvariantCulture, out T value))
                return false;
            values.Add(value);
        }
        return true;
    }

    private static Option<T[]> Numbers<T>(string text) where T : struct, INumberBase<T> => new List<T>() is var values && Appended(text, values) ? values.ToArray() : None;

    private static Option<T> Single<T>(string text) where T : struct, INumberBase<T> => Numbers<T>(text).Bind(static values => values is [var held] ? Some(held) : None);

    private static Option<Vector3> Triple(string text) => Numbers<float>(text).Bind(static values => values is [var r, var g, var b] ? Some(new Vector3(r, g, b)) : None);

    private static Option<(Vector3 Low, Vector3 High)> Interval(string text) => Numbers<float>(text).Bind(static values => values is [var low, var high] ? Some((new Vector3(low), new Vector3(high))) : None);

    private static string Spaced(Vector3 value) => string.Create(CultureInfo.InvariantCulture, $"{value.X} {value.Y} {value.Z}");

    private static StringBuilder Rows<T>(StringBuilder text, ReadOnlySpan<T> values, int width) where T : INumberBase<T> {
        for (int at = 0; at < values.Length; at++)
            text = text.Append(CultureInfo.InvariantCulture, $"{values[at]}{(at % width == width - 1 ? '\n' : ' ')}");
        return text;
    }

    private sealed record Scan(HashMap<string, (string Value, int Line)> Keywords, ImmutableArray<float> Values, Seq<(int Start, int End, int Line)> Rows) {
        public static Fin<Scan> Of(string text, Seq<string> keywords) {
            (HashMap<string, (string Value, int Line)> stated, List<float> values, List<(int Start, int End, int Line)> rows, int number) = ([], [], [], 0);
            foreach (ReadOnlySpan<char> raw in text.AsSpan().EnumerateLines()) {
                ReadOnlySpan<char> line = raw.Trim();
                (int start, number) = (values.Count, number + 1);
                if (line.IsEmpty || line[0] == '#')
                    continue;
                if (Appended(line, values)) {
                    rows.Add((start, values.Count, number));
                    continue;
                }
                values.RemoveRange(start, values.Count - start);
                int split = line.IndexOfAny(Blanks) is var at and >= 0 ? at : line.Length;
                string word = line[..split].ToString();
                if ((keywords.IsEmpty ? Some(word) : keywords.Find(known => string.Equals(known, word, StringComparison.OrdinalIgnoreCase))).Filter(key => !stated.ContainsKey(key)).Case is not string key)
                    return Fault.Of(ImagingReason.Malformed, word, number);
                stated = stated.Add(key, (line[split..].Trim().ToString(), number));
            }
            return new Scan(stated, [.. values], toSeq(rows));
        }

        public ReadOnlySpan<float> Row(int row) => row < Rows.Count ? Values.AsSpan()[Rows[row].Start..Rows[row].End] : [];

        public Option<int> Line(int row) => Rows.At(row).Map(static held => held.Line);

        public Fin<Option<T>> Stated<T>(string keyword, Func<string, Option<T>> parse) =>
            Keywords.Find(keyword).Traverse(held => parse(held.Value).ToFin(Fault.Of(ImagingReason.Malformed, keyword, held.Line))).As();

        public Fin<ReadOnlyMemory<float>> Table(int first, int width, Int128 count) =>
            Rows.Count - first != count
                ? Fault.Of(ImagingReason.Miscounted, (count, Rows.Count - first))
                : Rows.Skip(first).Find(row => row.End - row.Start != width).Match(
                    Some: row => Fin.Fail<ReadOnlyMemory<float>>(Fault.Of(ImagingReason.Malformed, width, row.Line)),
                    None: () => Values.AsMemory()[(Values.Length - (int)(width * count))..]);
    }
}
