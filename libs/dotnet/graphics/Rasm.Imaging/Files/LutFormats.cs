using System.Buffers;
using System.Buffers.Binary;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Unicode;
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
    private const string Mesh = "Mesh";
    private const int NodesPerThread = 1 << 14;
    private static readonly (Vector3 Low, Vector3 High) s_unitDomain = (Vector3.Zero, Vector3.One);
    private static readonly SearchValues<char> s_breaks = SearchValues.Create("\r\n");

    public string Extension { get; }

    public Func<ReadOnlyMemory<byte>, Fin<ColorTransform>> Decode { get; }

    public Func<ColorTransform, string, FileMetadata, Fin<Func<Stream, IO<Unit>>>> Encode { get; }

    public static IO<ColorTransform> Read(string path)
        => IO.liftAsync(env => File.ReadAllBytesAsync(path, env.Token)).Bind(bytes => IO.lift(
                toSeq(Items).Filter(format => string.Equals(format.Extension, Path.GetExtension(path), StringComparison.OrdinalIgnoreCase)).FoldWhile(
                    Fin.Fail<ColorTransform>(Fault.Of(ImagingReason.UnknownFormat, path)),
                    (_, format) => format.Decode(bytes),
                    static step => step.State.IsFail)))
            | @catch(
                static error => error.HasException<IOException>() || error.HasException<UnauthorizedAccessException>(),
                error => IO.fail<ColorTransform>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static Fin<Func<Stream, IO<Unit>>> Written<T>(Option<T> content, string key, Func<T, Stream, IO<Unit>> write)
        => content.ToFin(Fault.Of(ImagingReason.Unsupported, key)).Map<Func<Stream, IO<Unit>>>(held => stream => write(held, stream));

    // --- [CUBE]

    private static Fin<ColorTransform> ParseCube(Memory<char> text)
        => from scan in Scan.Of(text, ["TITLE", Lut1DSize, Lut3DSize, DomainMin, DomainMax, Lut1DInputRange, Lut3DInputRange])
           let sized = fun(static (string value) => Numbers(value).Bind(static held => Sized(held, 1)))
           from stated in (scan.Stated(Lut1DSize, sized), scan.Stated(Lut3DSize, sized), scan.Stated(DomainMin, Triple), scan.Stated(DomainMax, Triple), scan.Stated(Lut1DInputRange, Interval), scan.Stated(Lut3DInputRange, Interval))
               .Apply(static (curve, lattice, low, high, curveRange, latticeRange) => (Curve: curve, Lattice: lattice, Domain: (low.IfNone(Vector3.Zero), high.IfNone(Vector3.One)), CurveRange: curveRange, LatticeRange: latticeRange))
               .As()
           from _ in Fault.Unless(stated.Curve.IsSome || stated.Lattice.IsSome, ImagingReason.Missing, (Lut1DSize, Lut3DSize))
           let length = stated.Curve.IfNone(0)
           from rows in scan.Table(0, 3, (Int128)length + Cubed(stated.Lattice.IfNone(0)))
           from steps in (stated.Curve.ToSeq().Map(_ => Curve(rows.AsMemory(0, 3 * length), stated.CurveRange.IfNone(stated.Domain)))
                   + stated.Lattice.ToSeq().Map(size => Lattice(size, rows.AsMemory(3 * length), stated.LatticeRange.IfNone(stated.Domain))))
               .Traverse(static step => step).As()
           select ColorTransform.Of(steps);

    private static Option<Seq<Section>> RenderCube(ColorTransform table, string name)
        => from parts in Parts(table)
           where parts is not These<Lut1D, Lut3D>.Both(var shaper, var cube) || (Uniform(shaper.DomainMinimum, shaper.DomainMaximum) && Uniform(cube.DomainMinimum, cube.DomainMaximum))
           select parts.Match(
               This: curve => Seq(Section.Of(string.Create(CultureInfo.InvariantCulture, $"TITLE \"{name}\"\n{Lut1DSize} {curve.Length}\n{Bounded(None, curve.DomainMinimum, curve.DomainMaximum)}"), () => curve.Data, 3)),
               That: lattice => Seq(Section.Of(string.Create(CultureInfo.InvariantCulture, $"TITLE \"{name}\"\n{Lut3DSize} {lattice.Size}\n{Bounded(None, lattice.DomainMinimum, lattice.DomainMaximum)}"), () => lattice.Data, 3)),
               Both: (curve, lattice) => Seq(
                   Section.Of(
                       string.Create(CultureInfo.InvariantCulture, $"# {name}\n{Lut1DSize} {curve.Length}\n{Bounded(Lut1DInputRange, curve.DomainMinimum, curve.DomainMaximum)}{Lut3DSize} {lattice.Size}\n{Bounded(Lut3DInputRange, lattice.DomainMinimum, lattice.DomainMaximum)}"),
                       () => curve.Data, 3),
                   Section.Of("", () => lattice.Data, 3)));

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
                   scan.Stated(Components, static value => Single<int>(value).Filter(static width => width is 1 or 2 or 3)).Bind(static width => width.ToFin(Fault.Of(ImagingReason.Missing, Components))))
               .Apply(static (_, domain, length, width) => (Domain: domain.IfNone(s_unitDomain), Length: length, Width: width))
               .As()
           from rows in scan.Table(0, stated.Width, stated.Length)
           from table in Curve(stated.Width switch { 3 => rows, 2 => Padded(rows, stated.Length), _ => Interleaved(rows, rows, rows) }, stated.Domain)
           select table;

    private static Option<Seq<Section>> RenderSpi1d(ColorTransform table, string name)
        => from curve in Parts(table).Bind(static parts => parts is These<Lut1D, Lut3D>.This(var held) && Uniform(held.DomainMinimum, held.DomainMaximum) ? Some(held) : None)
           let width = Enumerable.Range(0, curve.Length).All(row => curve.Data.Slice(3 * row, 3) is [var red, var green, var blue] && red == green && red == blue) ? 1 : 3
           let rows = width is 1 ? curve.Channel(0).ToArray() : []
           select Seq(
               Section.Of(
                   string.Create(CultureInfo.InvariantCulture, $"{Version} 1\n{From} {curve.DomainMinimum.X} {curve.DomainMaximum.X}\n{Length} {curve.Length}\n{Components} {width}\n{{\n"),
                   () => width is 1 ? rows : curve.Data, width),
               Section.Of("}\n", static () => [], width));

    private static Fin<ColorTransform> ParseSpi3d(Memory<char> text)
        => from scan in Scan.Of(text, [SpiLut])
           from header in Fault.Unless(scan.Keywords.ContainsKey(SpiLut), ImagingReason.Missing, SpiLut)
           from size in (scan.Row(0) is [3f, 3f] ? Sized(scan.Row(1), 3) : None).ToFin(Fault.Of(ImagingReason.Malformed, SpiLut, scan.Line(1)))
           from rows in scan.Table(2, 6, Cubed(size))
           from samples in Placed(rows, size, scan.Line)
           from table in Lattice(size, samples, s_unitDomain)
           select table;

    private static Option<Seq<Section>> RenderSpi3d(ColorTransform table, string name)
        => UnitLattice(table).Map(static lattice => Seq(new Section(
            string.Create(CultureInfo.InvariantCulture, $"{SpiLut} 1.0\n3 3\n{lattice.Size} {lattice.Size} {lattice.Size}\n"),
            lattice.Data.Length / 3,
            (node, text) => {
                Vector3 color = new(lattice.Data.Slice(3 * node, 3));
                _ = Utf8.TryWrite(text.GetSpan(128), CultureInfo.InvariantCulture, $"{node % lattice.Size} {node / lattice.Size % lattice.Size} {node / lattice.Size / lattice.Size} {color.X} {color.Y} {color.Z}\n", out int written);
                text.Advance(written);
            })));

    private static unsafe Fin<float[]> Placed(float[] rows, int size, Func<int, Option<int>> line) {
        float[] samples = GC.AllocateUninitializedArray<float>(rows.Length / 2);
        samples.AsSpan().Fill(float.NaN);
        fixed (float* from = rows)
        fixed (float* into = samples)
            ParallelHelper.For(0, rows.Length / 6, new Placement((Vector3*)from, (Vector3*)into, size), NodesPerThread);
        return TensorPrimitives.IsNaNAny(samples) ? Misplaced() : samples;

        Fin<float[]> Misplaced() {
            (int Row, Vector3 Index)[] records = [.. Enumerable.Range(0, rows.Length / 6).Select(row => (row, new Vector3(rows.AsSpan(6 * row, 3))))];
            (int row, Vector3 index) = records.Except(records.Where(record => Placement.Inside(record.Index, size)).DistinctBy(static record => record.Index)).First();
            return Fault.Of(ImagingReason.Malformed, index, line(row + 2));
        }
    }

    private readonly unsafe struct Placement(Vector3* records, Vector3* nodes, int size) : IAction {
        public static bool Inside(Vector3 index, int size) => Vector3.Clamp(Vector3.Truncate(index), Vector3.Zero, new Vector3(size - 1)) == index;

        public void Invoke(int i) {
            Vector3 index = records[2 * i];
            _ = Inside(index, size) ? nodes[((((int)index.Z * size) + (int)index.Y) * size) + (int)index.X] = records[(2 * i) + 1] : index;
        }
    }

    private static Fin<ColorTransform> ParseSpiMatrix(Memory<char> text)
        => from scan in Scan.Of(text, [])
           let values = scan.Rows.SelectMany((_, row) => scan.Row(row)).ToArray()
           from _ in Fault.Unless(scan.Keywords.IsEmpty && values.Length is 12, ImagingReason.Malformed, values.Length)
           let matrix = Homogeneous(values, 4)
           select (ColorTransform)new ColorTransform.Affine(matrix with { Translation = matrix.Translation / ushort.MaxValue });

    private static Option<Seq<Section>> RenderSpiMatrix(ColorTransform table, string name)
        => from matrix in table.Steps is [ColorTransform.Affine held] ? Some(held.Matrix) : None
           let cells = Cells(matrix with { Translation = matrix.Translation * ushort.MaxValue }, 4)
           select Seq(Section.Of("", () => cells, 4));

    // --- [AUTODESK]

    private static Fin<ColorTransform> Parse3dl(Memory<char> text)
        => from scan in Scan.Of(text, [])
           let first = scan.Row(0)
           from mesh in (first switch {
               { Length: <= 3 } => Edge(scan.Rows.Length).Map(static edge => (Rows: 0, Size: edge)),
               var ramp when Ramped(ramp) => Some((Rows: 1, Size: ramp.Length)),
               _ => None,
           }).ToFin(Fault.Of(ImagingReason.Malformed, first.Length, scan.Line(0)))
           from rows in scan.Table(mesh.Rows, 3, Cubed(mesh.Size))
           let range = (Low: TensorPrimitives.Min(rows), High: TensorPrimitives.Max(rows))
           from stated in scan.Stated(Mesh, static value => Numbers(value).Bind(static held => held is [_, >= 8f and <= 16f and var output] && float.IsInteger(output) ? Some((int)output) : None))
           from bits in (stated | Inferred(range.High)).ToFin(Fault.Of(ImagingReason.Range, range.High))
           from levels in Quantizer.Validated(1 << bits)
           from _ in Fault.Unless(range.Low >= 0f && TensorPrimitives.IsIntegerAll(rows), ImagingReason.Malformed, range.Low)
           from table in Lattice(mesh.Size, Transposed(rows, mesh.Size, 1f / levels.MaxCode), s_unitDomain)
           select table;

    private static Option<Seq<Section>> Render3dl(ColorTransform table, string name)
        => from lattice in UnitLattice(table)
           where lattice.Size > 3 && !lattice.Data.ContainsAnyExceptInRange(0f, 1f)
           from mesh in OutputDepth.UInt10.Levels
           let peak = TensorPrimitives.Max(lattice.Data)
           let depths = Seq(OutputDepth.UInt12, OutputDepth.UInt16).Choose(static depth => depth.Levels.Map(levels => (depth.Bits, Levels: levels)))
           let legible = depths.Find(held => Inferred(float.Round(peak * held.Levels.MaxCode, MidpointRounding.AwayFromZero)) == Some(held.Bits))
           from depth in legible | depths.Last
           let ramp = Quantized(Generate.LinearSpacedMap(lattice.Size, 0d, 1d, static value => (float)value), mesh)
           let codes = Quantized(Transposed(lattice.Data, lattice.Size, 1f), depth.Levels)
           select Seq(
               Section.Of(legible.IsSome ? "" : string.Create(CultureInfo.InvariantCulture, $"{Mesh} {int.Log2(lattice.Size - 1)} {depth.Bits}\n"), () => ramp, ramp.Length),
               Section.Of("", () => codes, 3));

    private static bool Ramped(ReadOnlySpan<float> mesh) {
        float[] offsets = Generate.LinearSpacedMap(mesh.Length, 0d, mesh[^1], static value => (float)value);
        TensorPrimitives.Subtract(mesh, offsets, offsets);
        return mesh[^1] >= mesh.Length - 1 && TensorPrimitives.MaxMagnitude(offsets) <= 1f;
    }

    private static float[] Quantized(float[] values, Quantizer levels) {
        levels.Coded(values, values);
        return values;
    }

    private static Option<int> Inferred(float maximum)
        => maximum < 128f ? None : Seq(8, 10, 12).Find(bits => maximum <= (2f * ((1 << bits) - 1)) + 1f) | Some(16);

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
               let reached = fun((float level) => Across(prelut.Channels, held => held.Inputs[0] + ((level - held.Outputs[0]) * (held.Inputs[1] - held.Inputs[0]) / (held.Outputs[1] - held.Outputs[0]))))
               let domain = linear ? (reached(0f), reached(1f)) : s_unitDomain
               from body in cube ? Lattice(size, rows, domain) : Curve(rows, domain)
               from shaper in Some(prelut.Channels.Map(static held => Sampled(held.Inputs, held.Outputs)))
                   .Filter(_ => !linear && prelut.Channels.Exists(static held => !held.Inputs.AsSpan().SequenceEqual(held.Outputs)))
                   .Traverse(curves => Curve(Interleaved(curves[0], curves[1], curves[2]), (Across(prelut.Channels, static held => held.Inputs[0]), Across(prelut.Channels, static held => held.Inputs[^1]))))
                   .As()
               select ColorTransform.Of(shaper.ToSeq().Add(body));
    }

    private static Span<char> Metadata(Span<char> text)
        => text.IndexOf(MetadataBegin, StringComparison.OrdinalIgnoreCase) is var begin and >= 0 && text[begin..].IndexOf(MetadataEnd, StringComparison.OrdinalIgnoreCase) is var length and >= 0
            ? text.Slice(begin, length + MetadataEnd.Length)
            : [];

    private static Option<Seq<Section>> RenderCsp(ColorTransform table, string name)
        => Parts(table).Map(parts => {
            string head = $"{CspLut}\n{(parts is These<Lut1D, Lut3D>.This ? Csp1D : Csp3D)}\n\n{MetadataBegin}\n{name}\n{MetadataEnd}\n\n";
            Seq<Section> prelut = Seq(0, 1, 2).Bind(channel => {
                (float[] inputs, float[] outputs) = parts.Match<(float[], float[])>(
                    This: curve => ([curve.DomainMinimum[channel], curve.DomainMaximum[channel]], [0f, 1f]),
                    That: lattice => ([lattice.DomainMinimum[channel], lattice.DomainMaximum[channel]], [0f, 1f]),
                    Both: (shaper, lattice) => (
                        Generate.LinearSpacedMap(shaper.Length, shaper.DomainMinimum[channel], shaper.DomainMaximum[channel], static value => (float)value),
                        Normalized(shaper.Channel(channel).ToArray(), lattice.DomainMinimum[channel], lattice.DomainMaximum[channel])));
                return Seq(Section.Of(string.Create(CultureInfo.InvariantCulture, $"{(channel is 0 ? head : "")}{inputs.Length}\n"), () => inputs, inputs.Length), Section.Of("", () => outputs, outputs.Length));
            });
            Section Body(Lut3D lattice) => Section.Of(string.Create(CultureInfo.InvariantCulture, $"\n{lattice.Size} {lattice.Size} {lattice.Size}\n"), () => lattice.Data, 3);
            return prelut.Add(parts.Match(This: static curve => Section.Of(string.Create(CultureInfo.InvariantCulture, $"\n{curve.Length}\n"), () => curve.Data, 3), That: Body, Both: (_, lattice) => Body(lattice)));
        });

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
            (2d * Secant(0, 1)) - Secant(0, 2),
            .. Enumerable.Range(0, x.Length - 2).Select(at => Secant(at, at + 2)),
            (2d * Secant(x.Length - 2, x.Length - 1)) - Secant(x.Length - 3, x.Length - 1),
        ]);
        return Generate.LinearSpacedMap(ushort.MaxValue + 1, x[0], x[^1], value => (float)spline.Interpolate(value));
    }

    private static float[] Normalized(float[] values, float low, float high) {
        TensorPrimitives.Subtract(values, low, values);
        TensorPrimitives.Divide(values, high - low, values);
        return values;
    }

    // --- [IMAGES]

    private static LutFormat Lookup(string key, Func<int, Option<int>> width, Func<int, int, int> run)
        => new(key, ".png",
            bytes => Try.lift(() => SixLabors.ImageSharp.Image.Load<Rgb48>(bytes.Span)).Run().MapFail(error => Fault.Of(ImagingReason.Refused, key, inner: error)).Bind(image => {
                using Image<Rgb48> owned = image;
                return Edge((long)owned.Width * owned.Height).Filter(edge => width(edge) == owned.Width).ToFin(Fault.Of(ImagingReason.UnknownFormat, (owned.Width, owned.Height))).Bind(edge => {
                    float[] samples = GC.AllocateUninitializedArray<float>(3 * edge * edge * edge);
                    ParallelHelper.For(0, edge * edge, new TileRead(owned, edge, run, samples), 1 + (NodesPerThread / edge));
                    return Lattice(edge, samples, s_unitDomain);
                });
            }),
            (table, name, metadata) => Written(
                from cube in UnitLattice(table)
                where !cube.Data.ContainsAnyExceptInRange(0f, 1f)
                from extent in width(cube.Size).Bind(columns => PixelExtent.Validated(columns, (int)(Cubed(cube.Size) / columns)).ToOption())
                select (Cube: cube, Extent: extent),
                key,
                (held, stream) => PixelFrame.Filled(held.Extent, texels => IO.lift(() => ParallelHelper.For(0, held.Cube.Size * held.Cube.Size, new TileWrite(held.Cube, run, texels), 1 + (NodesPerThread / held.Cube.Size))))
                    .Bind(frame => new ImageFile.Raster(frame, None, Alpha: false, new RasterCodec.Png(Wide: true)).Write(metadata with { Fields = metadata.Fields.AddOrUpdate("Title", name) }, stream))));

    private readonly struct TileRead(Image<Rgb48> image, int edge, Func<int, int, int> run, float[] samples) : IAction {
        public void Invoke(int i) {
            Span<float> row = samples.AsSpan(3 * edge * run(i, edge), 3 * edge);
            TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<Rgb48, ushort>(image.DangerousGetPixelRowMemory(i * edge / image.Width).Span.Slice(i * edge % image.Width, edge)), row);
            TensorPrimitives.Divide(row, ushort.MaxValue, row);
        }
    }

    private readonly struct TileWrite(Lut3D cube, Func<int, int, int> run, Memory2D<Vector4> texels) : IAction {
        public void Invoke(int i)
            => MemoryMarshal.Cast<float, Vector3>(cube.Data).Slice(run(i, cube.Size) * cube.Size, cube.Size)
                .Into(texels.Span.GetRowSpan(i * cube.Size / texels.Width).Slice(i * cube.Size % texels.Width, cube.Size), default(Solid));
    }

    private readonly struct Solid : IKernel<Vector3, Vector4> {
        public Vector4 Invoke(Vector3 source) => new(source, 1f);
    }

    private static Fin<ColorTransform> Volume(ReadOnlyMemory<byte> bytes) {
        const int Header = 148;
        return from _ in Fault.Unless(bytes.Length >= Header && bytes.Span.StartsWith("DDS "u8) && bytes.Span[84..].StartsWith("DX10"u8), ImagingReason.Unsupported, bytes.Length)
               let field = fun((int offset) => BinaryPrimitives.ReadInt32LittleEndian(bytes.Span[offset..]))
               let shape = (Height: field(12), Width: field(16), Depth: field(24), Format: field(128))
               from cubic in Fault.Unless(shape is { Width: > 0, Format: 67 } && shape.Height == shape.Width && shape.Depth == shape.Width && bytes.Length >= Header + (sizeof(uint) * Cubed(shape.Width)), ImagingReason.Unsupported, (bytes.Length, shape.Width, shape.Height, shape.Depth, shape.Format))
               from table in Lattice(shape.Width, Texels(bytes.Span.Slice(Header, sizeof(uint) * (int)Cubed(shape.Width))), s_unitDomain)
               select table;

        static float[] Texels(ReadOnlySpan<byte> texels) {
            float[] samples = GC.AllocateUninitializedArray<float>(3 * texels.Length / sizeof(uint));
            MemoryMarshal.Cast<byte, uint>(texels).Into(MemoryMarshal.Cast<float, Vector3>(samples.AsSpan()), default(SharedExponent));
            return samples;
        }
    }

    private readonly struct SharedExponent : IKernel<uint, Vector3> {
        public Vector3 Invoke(uint source)
            => new Vector3(BitHelper.ExtractRange(source, 0, 9), BitHelper.ExtractRange(source, 9, 9), BitHelper.ExtractRange(source, 18, 9)) * float.ScaleB(1f, (int)BitHelper.ExtractRange(source, 27, 5) - 24);
    }

    // --- [TABLES]

    private static Option<These<Lut1D, Lut3D>> Parts(ColorTransform table)
        => table.Steps switch {
            [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table: { HalfDomain: false } curve }] => This<Lut1D, Lut3D>(curve),
            [ColorTransform.Cube { Lattice: var lattice }] => That<Lut1D, Lut3D>(lattice),
            [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table: { HalfDomain: false } curve }, ColorTransform.Cube { Lattice: var lattice }] => Both(curve, lattice),
            _ => None,
        };

    private static Option<Lut3D> UnitLattice(ColorTransform table)
        => table.Steps is [ColorTransform.Cube { Lattice: var lattice }] && (lattice.DomainMinimum, lattice.DomainMaximum) == s_unitDomain ? Some(lattice) : None;

    private static Fin<ColorTransform> Curve(ReadOnlyMemory<float> rows, (Vector3 Low, Vector3 High) domain, bool halfDomain = false, bool hueAdjust = false)
        => Lut1D.From(rows, domain.Low, domain.High, halfDomain).Map(curve => (ColorTransform)new ColorTransform.ChannelCurve(curve, hueAdjust));

    private static Fin<ColorTransform> Lattice(int size, ReadOnlyMemory<float> rows, (Vector3 Low, Vector3 High) domain, LutInterpolation interpolation = LutInterpolation.Tetrahedral)
        => Lut3D.From(size, rows, domain.Low, domain.High).Map(lattice => (ColorTransform)new ColorTransform.Cube(lattice, interpolation));

    private static Int128 Cubed(int size) => (Int128)size * size * size;

    private static Option<int> Edge(long count)
        => Some(int.CreateSaturating(double.Round(double.Cbrt(count), MidpointRounding.ToEven))).Filter(edge => edge >= 2 && Cubed(edge) == count);

    private static Option<int> Sized(ReadOnlySpan<float> row, int axes)
        => row is [>= 2f and var size, ..] && row.Length == axes && !row.ContainsAnyExcept(size) && float.IsInteger(size) ? Some(int.CreateSaturating(size)) : None;

    private static bool Uniform(Vector3 minimum, Vector3 maximum) => minimum == new Vector3(minimum.X) && maximum == new Vector3(maximum.X);

    private static Vector3 Across<T>(Seq<T> channels, Func<T, float> channel) => new(channel(channels[0]), channel(channels[1]), channel(channels[2]));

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

    private static unsafe float[] Transposed(ReadOnlySpan<float> values, int edge, float scale) {
        float[] reordered = GC.AllocateUninitializedArray<float>(values.Length);
        fixed (float* from = values)
        fixed (float* into = reordered)
            ParallelHelper.For(0, values.Length / 3, new Transposition((Vector3*)from, (Vector3*)into, edge, scale), NodesPerThread);
        return reordered;
    }

    private readonly unsafe struct Transposition(Vector3* source, Vector3* destination, int edge, float scale) : IAction {
        public void Invoke(int i) => destination[i] = source[(((i % edge * edge) + (i / edge % edge)) * edge) + (i / edge / edge)] * scale;
    }

    private static float[] Padded(ReadOnlySpan<float> pairs, int length) {
        float[] rows = new float[3 * length];
        pairs.AsSpan2D(length, 2).CopyTo(new Span2D<float>(rows, length, 3)[.., ..2]);
        return rows;
    }

    private static float[] Interleaved(ReadOnlySpan<float> red, ReadOnlySpan<float> green, ReadOnlySpan<float> blue) {
        float[] rows = GC.AllocateUninitializedArray<float>(3 * red.Length);
        Span2D<float> grid = new(rows, red.Length, 3);
        red.CopyTo(grid.GetColumn(0));
        green.CopyTo(grid.GetColumn(1));
        blue.CopyTo(grid.GetColumn(2));
        return rows;
    }

    // --- [TEXT]

    private static LutFormat Text(string key, Func<Memory<char>, Fin<ColorTransform>> parse, Func<ColorTransform, string, Option<Seq<Section>>> render)
        => new(key, $".{key}",
            bytes => {
                using StreamReader reader = new(bytes.AsStream());
                using MemoryOwner<char> text = MemoryOwner<char>.Allocate(bytes.Length);
                return parse(text.Memory[..reader.ReadBlock(text.Span)]);
            },
            (table, name, _) => Written(render(table, name), key, static (sections, stream) => Section.Written(sections, (text, token) => stream.WriteAsync(text, token))));

    private static string Spaced(Vector3 value) => string.Create(CultureInfo.InvariantCulture, $"{value.X} {value.Y} {value.Z}");

    private static Option<T> Single<T>(string text) where T : struct, INumberBase<T>
        => T.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out T value) ? Some(value) : None;

    private static Option<float[]> Numbers(string text) => Numbers(text, (text.Length + 1) / 2);

    private static Option<float[]> Numbers(ReadOnlySpan<char> text, int capacity) {
        using SpanOwner<System.Range> tokens = SpanOwner<System.Range>.Allocate(capacity);
        float[] values = GC.AllocateUninitializedArray<float>(text.SplitAny(tokens.Span, ReadOnlySpan<char>.Empty, StringSplitOptions.RemoveEmptyEntries));
        Parsed(text, tokens.Span[..values.Length], values);
        return TensorPrimitives.IsNaNAny(values) ? None : values;
    }

    private static Option<Vector3> Triple(string text) => Numbers(text).Bind(static values => values is [var r, var g, var b] ? Some(new Vector3(r, g, b)) : None);

    private static Option<(Vector3 Low, Vector3 High)> Interval(string text) => Numbers(text).Bind(static values => values is [var low, var high] ? Some((new Vector3(low), new Vector3(high))) : None);

    private static unsafe void Parsed(ReadOnlySpan<char> text, ReadOnlySpan<System.Range> tokens, Span<float> values) {
        fixed (char* start = text)
            tokens.Into(values, new Number(start));
    }

    private readonly unsafe struct Number(char* text) : IKernel<System.Range, float> {
        public float Invoke(System.Range source)
            => float.TryParse(new ReadOnlySpan<char>(text + source.Start.Value, source.End.Value - source.Start.Value), NumberStyles.Float, CultureInfo.InvariantCulture, out float value) ? value : float.NaN;
    }

    private sealed record Scan(ReadOnlyMemory<char> Text, System.Range[] Rows, HashMap<string, System.Range> Keywords) {
        private const int RowsPerThread = 1 << 12;

        public static Fin<Scan> Of(ReadOnlyMemory<char> text, Seq<string> keywords) {
            System.Range[] split = new System.Range[text.Span.CountAny(s_breaks) + 1];
            ArraySegment<System.Range> lines = new(split, 0, text.Span.SplitAny(split, "\r\n", StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries));
            return toSeq(lines.Where(line => !Numeric(text.Span[line]) && text.Span[line][0] is not '#'))
                .FoldM(HashMap<string, System.Range>(), (held, line) => {
                    string word = Word(text.Span[line]).ToString();
                    return (keywords.IsEmpty ? Some(word) : keywords.Find(known => string.Equals(known, word, StringComparison.OrdinalIgnoreCase))).Filter(key => !held.ContainsKey(key))
                        .ToFin(Fault.Of(ImagingReason.Malformed, word, LineOf(text, line)))
                        .Map(key => held.Add(key, line));
                }).As()
                .Map(stated => new Scan(text, [.. lines.Where(line => Numeric(text.Span[line]))], stated));
        }

        public float[] Row(int row) => Text.Span[Rows.ElementAtOrDefault(row)] switch { var line => Numbers(line, (line.Length + 1) / 2).IfNone([]) };

        public Option<int> Line(int row) => row < Rows.Length ? Some(LineOf(Text, Rows[row])) : None;

        public Fin<Option<T>> Stated<T>(string keyword, Func<string, Option<T>> parse)
            => Keywords.Find(keyword).Traverse(line => Text.Span[line] switch {
                var stated => parse(stated[Word(stated).Length..].TrimStart().ToString()).ToFin(Fault.Of(ImagingReason.Malformed, keyword, LineOf(Text, line))),
            }).As();

        public Fin<float[]> Table(int first, int width, Int128 count)
            => Fault.Unless(Rows.Length - first == count, ImagingReason.Miscounted, (count, Rows.Length - first)).Bind(Fin<float[]> (_) => {
                float[] values = GC.AllocateUninitializedArray<float>(width * (Rows.Length - first));
                ParallelHelper.For(first, Rows.Length, new Records(Text, Rows, first, width, values), RowsPerThread);
                return TensorPrimitives.IsNaNAny(values) ? Fault.Of(ImagingReason.Malformed, width, Line(first + (TensorPrimitives.IndexOfMax(values) / width))) : values;
            });

        private static bool Numeric(ReadOnlySpan<char> line) => line[0] is (>= '0' and <= '9') or '.' or '-' or '+' && Word(line)[^1] is (>= '0' and <= '9') or '.';

        private static ReadOnlySpan<char> Word(ReadOnlySpan<char> line) => line[..(line.IndexOfAny(' ', '\t') is var end and >= 0 ? end : line.Length)];

        private static int LineOf(ReadOnlyMemory<char> text, System.Range line) => 1 + System.MemoryExtensions.Count(text.Span[..line.Start], '\n');

        private readonly struct Records(ReadOnlyMemory<char> text, System.Range[] rows, int first, int width, float[] values) : IAction {
            public void Invoke(int i) {
                Span<System.Range> tokens = stackalloc System.Range[width];
                ReadOnlySpan<char> line = text.Span[rows[i]];
                tokens[line.SplitAny(tokens, ReadOnlySpan<char>.Empty, StringSplitOptions.RemoveEmptyEntries)..].Clear();
                Parsed(line, tokens, values.AsSpan((i - first) * width, width));
            }
        }
    }

    private sealed record Section(string Head, int Rows, Action<int, ArrayPoolBufferWriter<byte>> Row) {
        private const int RowsPerBlock = 1 << 10;

        public static Section Of(string head, Func<ReadOnlySpan<float>> values, int width)
            => new(head, values().Length / width, (row, text) => ParallelHelper.For(row * width, (row + 1) * width, new Printed(values, width, text), int.MaxValue));

        public static IO<Unit> Written(Seq<Section> sections, Func<ReadOnlyMemory<byte>, CancellationToken, ValueTask> write) {
            (Section Section, int First)[] blocks = [.. sections.AsEnumerable().SelectMany(static section =>
                Enumerable.Sequence(0, int.Max(0, section.Rows - 1), RowsPerBlock).Select(first => (section, first)))];
            return Kernels.Ordered(
                blocks.Length,
                (index, text) => {
                    (Section section, int first) = blocks[index];
                    Encoding.UTF8.GetBytes(first is 0 ? section.Head : "", text);
                    Range(first, int.Min(RowsPerBlock, section.Rows - first)).Iter(row => section.Row(row, text));
                },
                async (_, text, token) => {
                    await write(text.WrittenMemory, token).ConfigureAwait(false);
                    return unit;
                });
        }

        private readonly struct Printed(Func<ReadOnlySpan<float>> values, int width, ArrayPoolBufferWriter<byte> text) : IAction {
            public void Invoke(int i) {
                Span<byte> span = text.GetSpan(32);
                _ = values()[i].TryFormat(span, out int written, default, CultureInfo.InvariantCulture);
                span[written] = (byte)(i % width == width - 1 ? '\n' : ' ');
                text.Advance(written + 1);
            }
        }
    }
}
