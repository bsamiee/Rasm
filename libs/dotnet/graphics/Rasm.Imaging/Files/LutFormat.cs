using System.Buffers.Binary;
using System.Collections;
using System.Globalization;
using System.IO.Hashing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Xml.Linq;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Storage.Digests;
using SixLabors.ImageSharp;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.PixelFormats;
using TinyEXR;
using static Rasm.Imaging.Files.LutText;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class LutFormat {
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
    private const string DatSize = "3DLUTSIZE";
    private const string GridSize = "grid_size";
    private const string GlobalTransform = "global_transform";
    private const string TruelightCube = "Truelight";
    private const string CurveLength = "lutLength";
    private const string CubeWidth = "width";
    private const string InputCurve = "InputLUT";
    private const string CubeRows = "Cube";
    private const string TableType = "Type";
    private const string TableBegin = "LUT:";

    internal static readonly (Vector3 Low, Vector3 High) s_unitDomain = (Vector3.Zero, Vector3.One);

    public static readonly LutFormat Cube = Text("cube", static text =>
        from scan in Scan.Of(text, ["TITLE", Lut1DSize, Lut3DSize, DomainMin, DomainMax, Lut1DInputRange, Lut3DInputRange])
        from stated in (
                scan.Stated(Lut1DSize, Edged), scan.Stated(Lut3DSize, Edged), scan.Stated(DomainMin, Triple), scan.Stated(DomainMax, Triple),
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
        select ColorTransform.Of(steps), static (table, name) =>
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
        select parts.Curve.Map(curve => Section.Of(head, curve)).ToSeq() + parts.Lattice.Map(lattice => Section.Of(both ? "" : head, lattice)).ToSeq(), shaped: true);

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
        let matrix = Gamut.Homogeneous(values, 4)
        select (ColorTransform)new ColorTransform.Affine(matrix with { Translation = matrix.Translation / ushort.MaxValue }), RenderSpiMatrix);

    public static readonly LutFormat Autodesk = Text("3dl", static text =>
        from scan in Scan.Of(text, [])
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
        select ColorTransform.Of(shaper.ToSeq().Add(table)), Render3dl);

    public static readonly LutFormat CineSpace = Text("csp", ParseCsp, static (table, name) =>
        from parts in Parts(table)
        let domain = parts.Lattice.Map(static lattice => (Low: lattice.DomainMinimum, High: lattice.DomainMaximum))
            | parts.Curve.Map(static curve => (Low: curve.DomainMinimum, High: curve.DomainMaximum))
        from bounds in domain
        let head = $"{CspLut}\n{(parts.Lattice.IsSome ? Csp3D : Csp1D)}\n\n{MetadataBegin}\n{name}\n{MetadataEnd}\n\n"
        select Seq(0, 1, 2).Bind(channel => {
            (float low, float high) = (bounds.Low[channel], bounds.High[channel]);
            (float[] inputs, Func<int, float> output) = parts.Curve.Filter(_ => parts.Lattice.IsSome).Match<(float[], Func<int, float>)>(
                Some: shaper => (Generate.LinearSpacedMap(shaper.Length, shaper.DomainMinimum[channel], shaper.DomainMaximum[channel], static value => (float)value),
                    at => (shaper.Data[3 * at + channel] - low) / (high - low)),
                None: () => ([low, high], static at => at));
            return Seq(
                new Section(string.Create(CultureInfo.InvariantCulture, $"{(channel is 0 ? head : "")}{inputs.Length}\n"), inputs.Length, inputs.Length, at => inputs[at]),
                new Section("", inputs.Length, inputs.Length, output));
        })
        + (parts.Lattice.Map(static lattice => Section.Of(string.Create(CultureInfo.InvariantCulture, $"\n{lattice.Size} {lattice.Size} {lattice.Size}\n"), lattice))
            | parts.Curve.Map(static curve => Section.Of(string.Create(CultureInfo.InvariantCulture, $"\n{curve.Length}\n"), curve))).ToSeq(), shaped: true);

    public static readonly LutFormat Itx = Volume("itx", Lut3DSize);

    public static readonly LutFormat PanasonicVlt = Volume("vlt", Lut3DSize, OutputDepth.UInt12.Levels,
        static name => $"# panasonic vlt file version 1.0\n# source vlt file \"{name}\"\n");

    public static readonly LutFormat DaVinciDat = Volume("dat", DatSize, redFirst: false, fallback: 33);

    public static readonly LutFormat PandoraMga = Pandora("mga");
    public static readonly LutFormat PandoraM3d = Pandora("m3d");

    public static readonly LutFormat NukeVectorField = Volume("vf", [GridSize, GlobalTransform, "data"], redFirst: false, None, static scan =>
        from size in scan.Required(GridSize, static text => Numbers(text).Bind(static held => Sized(held, 3)))
        from scaled in scan.Stated(GlobalTransform, static text => Numbers(text).Filter(static held => held is [_, _, _, 0f, _, _, _, 0f, _, _, _, 0f, 0f, 0f, 0f, 1f]))
        let matrix = scaled.Map(held => Gamut.Homogeneous([.. Enumerable.Range(0, 9).Select(at => held[at + at / 3] * size)], 3))
            .Filter(static held => Enumerable.Range(0, 9).Any(at => float.Abs(held[at / 3, at % 3] - Matrix4x4.Identity[at / 3, at % 3]) > 1e-5f))
        select (size, 1f, matrix.Map(ColorTransform (held) => new ColorTransform.Affine(held))),
        static (_, size) => string.Create(CultureInfo.InvariantCulture,
            $"#Inventor V2.1 ascii\n{GridSize} {size} {size} {size}\n{GlobalTransform} {1f / size} 0 0 0 0 {1f / size} 0 0 0 0 {1f / size} 0 0 0 0 1\ndata\n"));

    public static readonly LutFormat Truelight = Text("cub", static text =>
        from scan in Scan.Of(text, [TruelightCube, CurveLength, CubeWidth, InputCurve, CubeRows], commented: true)
        from named in Fault.Unless(scan.Keywords.ContainsKey(TruelightCube), ImagingReason.Missing, TruelightCube)
        from sizes in (scan.Stated(CurveLength, Edged), scan.Stated(CubeWidth, static value => Numbers(value).Bind(static held => Sized(held, 3))))
            .Apply(static (curve, cube) => (Curve: curve, Cube: cube)).As()
        from placed in Fault.Unless((scan.Keywords.Find(InputCurve), scan.Keywords.Find(CubeRows)).Apply(static (curve, cube) => curve.Start.Value < cube.Start.Value).As().IfNone(noneValue: true),
            ImagingReason.Malformed, CubeRows)
        from stated in Fault.Unless(sizes.Curve.IsSome || sizes.Cube.IsSome, ImagingReason.Missing, (CurveLength, CubeWidth))
        let length = 3 * sizes.Curve.IfNone(0)
        from rows in scan.Table(0, 3, sizes.Curve.IfNone(0) + Cubed(sizes.Cube.IfNone(0)))
        let shaper = Scaled(rows[..length], 1f / sizes.Cube.Map(static size => size - 1f).IfNone(1f))
        from curve in Some(shaper).Filter(held => held.Length > 0 && !(sizes.Cube.IsSome && Ramp(held))).Traverse(static held => Curve(held, s_unitDomain)).As()
        from cube in sizes.Cube.Traverse(size => Lattice(size, rows.AsMemory(length), s_unitDomain)).As()
        select ColorTransform.Of(curve.ToSeq() + cube.ToSeq()), static (table, _) =>
        from parts in Parts(table)
        where parts.Curve.ForAll(static curve => (curve.DomainMinimum, curve.DomainMaximum) == s_unitDomain)
            && parts.Lattice.ForAll(static lattice => (lattice.DomainMinimum, lattice.DomainMaximum) == s_unitDomain)
        let peak = parts.Lattice.Map(static lattice => lattice.Size - 1f).IfNone(1f)
        let length = parts.Curve.Map(static curve => curve.Length).IfNone(2)
        let width = parts.Lattice.Map(static held => string.Create(CultureInfo.InvariantCulture, $"# {CubeWidth} {held.Size} {held.Size} {held.Size}\n"))
        select new Section(string.Create(CultureInfo.InvariantCulture, $"# {TruelightCube} Cube v2.0\n# {CurveLength} {length}\n# iDims 3\n# oDims 3\n{string.Concat(width.ToSeq())}\n# {InputCurve}\n"),
                3 * length, 3, at => peak * parts.Curve.Map(curve => curve.Data[at]).IfNone(at / 3))
            .Cons(parts.Lattice.Map(static lattice => Section.Of($"\n# {CubeRows}\n", lattice)).ToSeq()).Add(new Section("\n# end\n")), shaped: true);

    public static readonly LutFormat Houdini = Text("houdini", ParseHoudini, RenderHoudini, shaped: true, extension: ".lut");
    public static readonly LutFormat Discreet = Text("discreet", ParseDiscreet, RenderDiscreet, extension: ".lut");

    public static readonly LutFormat IridasLook = Xml("look", ParseLook, static (table, _) => UnitLattice(table).Map(static lattice => new XElement("look", new XElement("LUT",
        new XElement("size", string.Create(CultureInfo.InvariantCulture, $"\"{lattice.Size}\"")),
        new XElement("data", $"\"{Convert.ToHexString(MemoryMarshal.AsBytes(lattice.Data))}\"")))));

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
        }).Bind(bytes => PictureFile.Sent(stream, bytes))), writesShapedLattice: false);

    public string Extension { get; }
    public Func<ReadOnlyMemory<byte>, Fin<ColorTransform>> Decode { get; }
    public Func<ColorTransform, string, FileMetadata, Fin<Func<Stream, IO<Unit>>>> Encode { get; }
    internal bool WritesShapedLattice { get; }

    // --- [FILES]

    private static readonly ConditionalWeakTable<ColorTransform, Lazy<UInt128>> s_digests = [];

    internal static UInt128 Digest(ColorTransform table)
        => s_digests.GetOrAdd(table, static transform => new(() => new XxHash128().Rows(transform.Steps, static (hash, step) => step switch {
            ColorTransform.Cube cube => hash.Text(nameof(ColorTransform.Cube)).Integer((int)cube.Interpolation).Flag(cube.Extended).Single(cube.KeptTone).Single(cube.KeptColor)
                .Vector(cube.Lattice.DomainMinimum).Vector(cube.Lattice.DomainMaximum).Bytes(MemoryMarshal.AsBytes(cube.Lattice.Data)),
            ColorTransform.ChannelCurve curve => hash.Text(nameof(ColorTransform.ChannelCurve)).Flag(curve.HueAdjust).Flag(curve.Table.HalfDomain)
                .Vector(curve.Table.DomainMinimum).Vector(curve.Table.DomainMaximum).Bytes(MemoryMarshal.AsBytes(curve.Table.Data))
                .Rows(curve.Inversion.IfNone([]), static (row, range) => row.Flag(range.Rising).Integer(range.Start).Integer(range.End)),
            ColorTransform.Affine affine => hash.Text(nameof(ColorTransform.Affine)).Matrix(affine.Matrix),
            _ => ProcessLists.Written(step, "", ProcessLists.Dialect.Ctf).Match(
                Some: node => hash.Text(node.ToString(SaveOptions.DisableFormatting)), None: () => hash.Integer(step.GetHashCode())),
        }).GetCurrentHashAsUInt128())).Value;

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

    // --- [SPI]

    private static Fin<ColorTransform> ParseSpi1d(Memory<char> text)
        => from scan in Scan.Of(text, [Version, From, Length, Components, "{", "}"])
           from stated in (
                   scan.Stated(Version, static value => value is "1" ? Some(unit) : None),
                   scan.Stated(From, Interval),
                   scan.Required(Length, Single<int>),
                   scan.Required(Components, static value => Single<int>(value).Filter(static width => width is 1 or 2 or 3)))
               .Apply(static (_, domain, length, width) => (Domain: domain.IfNone(s_unitDomain), Length: length, Width: width))
               .As()
           from rows in scan.Table(0, stated.Width, stated.Length)
           from table in Curve(stated.Width is 3 ? rows : Rows(stated.Length,
                   (row, channel) => (stated.Width, channel) switch { (1, _) => rows[row], (_, 2) => 0f, _ => rows[2 * row + channel] }), stated.Domain)
           select table;

    private static Option<Seq<Section>> RenderSpi1d(ColorTransform table, string name)
        => from curve in Parts(table).Bind(static parts => parts.Curve.Filter(held => parts.Lattice.IsNone && Uniform(held.DomainMinimum, held.DomainMaximum)))
           let width = Neutral(curve) ? 1 : 3
           select Seq(
               new Section(
                   string.Create(CultureInfo.InvariantCulture,
                       $"{Version} 1\n{From} {curve.DomainMinimum.X} {curve.DomainMaximum.X}\n{Length} {curve.Length}\n{Components} {width}\n{{\n"),
                   width * curve.Length, width, at => curve.Data[at * 3 / width]),
               new Section("}\n"));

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

    private static Fin<Option<ColorTransform>> Shaper(float[] codes, Option<int> line)
        => from valid in Fault.Unless(codes.Length > 0 && TensorPrimitives.IsIntegerAll(codes) && TensorPrimitives.Min(codes) >= 0f, ImagingReason.Malformed, Mesh, line)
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
           where parts.Curve.ForAll(static curve => (curve.DomainMinimum, curve.DomainMaximum) == s_unitDomain && !curve.Data.ContainsAnyExceptInRange(0f, 1f) && Neutral(curve))
           from mesh in (parts.Curve.IsSome ? OutputDepth.UInt16 : OutputDepth.UInt10).Levels
           let peak = TensorPrimitives.Max(lattice.Data)
           let depths = Seq(OutputDepth.UInt12, OutputDepth.UInt16).Choose(static depth => depth.Levels.Map(levels => (depth.Bits, Levels: levels)))
           let legible = depths.Find(held => Inferred(float.Round(peak * held.Levels.MaxCode, MidpointRounding.AwayFromZero)) == Some(held.Bits))
           from depth in legible | depths.Last
           let ramp = Quantized(parts.Curve.Match(Some: static curve => curve.Channel(0).ToArray(),
               None: () => Generate.LinearSpacedMap(lattice.Size, 0d, 1d, static value => (float)value)), mesh)
           where parts.Curve.IsNone || Inferred(TensorPrimitives.Max(ramp)) == Some(OutputDepth.UInt16.Bits)
           let codes = Quantized(Transposed(lattice.Data, lattice.Size), depth.Levels)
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

    // --- [VOLUMES]

    private static LutFormat Volume(string key, string keyword, Option<Quantizer> levels = default, Func<string, string>? prefix = null, bool redFirst = true, Option<int> fallback = default)
        => Volume(key, [keyword], redFirst, levels, scan =>
            from stated in scan.Stated(keyword, Edged)
            from size in (stated | fallback).ToFin(Fault.Of(ImagingReason.Missing, keyword))
            select (size, levels.Map(static coded => coded.MaxCode).IfNone(1f), Option<ColorTransform>.None),
            (name, size) => string.Create(CultureInfo.InvariantCulture, $"{prefix?.Invoke(name)}{keyword} {size}\n\n"));

    private static LutFormat Volume(string key, Seq<string> keywords, bool redFirst, Option<Quantizer> levels,
        Func<Scan, Fin<(int Size, float Peak, Option<ColorTransform> Before)>> stated, Func<string, int, string> head, bool numbered = false) {
        int width = numbered ? 4 : 3;
        return Text(key,
            text =>
                from scan in Scan.Of(text, keywords)
                from mesh in stated(scan)
                from rows in scan.Table(0, width, Cubed(mesh.Size))
                from counted in Fault.Unless(!numbered || Enumerable.Range(0, rows.Length / width).All(row => rows[width * row] == row), ImagingReason.Malformed, key)
                let colors = numbered ? Rows(rows.Length / width, (row, channel) => rows[width * row + 1 + channel]) : rows
                let scale = 1f / mesh.Peak
                from table in Lattice(mesh.Size, redFirst ? Scaled(colors, scale) : Transposed(colors, mesh.Size, scale), s_unitDomain)
                select ColorTransform.Of(mesh.Before.ToSeq().Add(table)),
            (table, name) =>
                from lattice in UnitLattice(table)
                where levels.IsNone || !lattice.Data.ContainsAnyExceptInRange(0f, 1f)
                let ordered = redFirst ? lattice.Data.ToArray() : Transposed(lattice.Data, lattice.Size)
                let values = levels.Map(held => Quantized(ordered, held)).IfNone(ordered)
                select Seq(new Section(head(name, lattice.Size), values.Length / 3 * width, width,
                    at => (Row: at / width, Column: at % width + 3 - width) switch { (var row, < 0) => row, var (row, column) => values[3 * row + column] })));
    }

    private static LutFormat Pandora(string key)
        => Volume(key, ["channel", "in", "out", "format", "values"], redFirst: false, OutputDepth.UInt16.Levels, static scan =>
            from described in (scan.Stated("channel", Worded("3d")), scan.Stated("format", Worded("lut")), scan.Stated("values", Worded("red green blue")))
                .Apply(static (_, _, _) => unit).As()
            from size in scan.Required("in", static text => Single<int>(text).Bind(static count => Edge(count)))
            from codes in scan.Required("out", static text => Single<int>(text).Filter(static count => count >= 2))
            select (size, codes - 1f, Option<ColorTransform>.None),
            static (_, size) => string.Create(CultureInfo.InvariantCulture, $"channel 3d\nin {Cubed(size)}\nout {ushort.MaxValue + 1}\nformat lut\nvalues red green blue\n"), numbered: true);

    private static float[] Scaled(float[] values, float scale) {
        TensorPrimitives.Multiply(values, scale, values);
        return values;
    }

    private static bool Ramp(float[] rows) => Enumerable.Range(0, rows.Length).All(at => float.Abs(rows[at] - at / 3 / (rows.Length / 3 - 1f)) <= 1e-5f);

    private static Fin<ColorTransform> ParseLook(XDocument document)
        => from root in Optional(document.Root).Filter(static held => held.Name.LocalName is "look").ToFin(Fault.Of(ImagingReason.Malformed, "look"))
           from masked in Fault.Unless(!root.Elements("mask").Any(static mask => mask.HasElements), ImagingReason.Unsupported, "mask")
           from lut in Optional(root.Element("LUT")).ToFin(Fault.Of(ImagingReason.Missing, "LUT"))
           from size in Optional(lut.Element("size")).Bind(static held => Edged(Unquoted(held.Value))).ToFin(Fault.Of(ImagingReason.Malformed, "size"))
           from bytes in Optional(lut.Element("data")).ToFin(Fault.Of(ImagingReason.Missing, "data"))
               .Bind(static held => Try.lift(() => Convert.FromHexString(Unquoted(held.Value))).Run().MapFail(static error => Fault.Of(ImagingReason.Malformed, "data", inner: error)))
           from complete in Fault.Unless(bytes.Length == 3 * sizeof(float) * Cubed(size), ImagingReason.Miscounted, (bytes.Length, size))
           from table in Lattice(size, bytes.AsMemory().Cast<byte, float>(), s_unitDomain)
           select table;

    private static string Unquoted(string text) => string.Concat(text.Where(static letter => letter is not '"' && !char.IsWhiteSpace(letter)));

    // --- [HOUDINI]

    private static Fin<ColorTransform> ParseHoudini(Memory<char> text) {
        return from begin in Some(text.Span.IndexOf(TableBegin, StringComparison.OrdinalIgnoreCase)).Filter(static at => at >= 0).ToFin(Fault.Of(ImagingReason.Missing, TableBegin))
               from scan in Scan.Of(text[..begin], [Version, "Format", TableType, From, "To", "Black", "White", Length])
               from stated in (
                       scan.Required(TableType, static value => Some(value.ToUpperInvariant())), scan.Stated(From, Interval),
                       scan.Stated("To", static value => Interval(value).Filter(static held => held == s_unitDomain)),
                       scan.Stated("Black", static value => Single<float>(value).Filter(static level => level is 0f)),
                       scan.Stated("White", static value => Single<float>(value).Filter(static level => level is 1f)),
                       scan.Required(Length, static value => Numbers(value).Filter(static held => System.Array.TrueForAll(held, static size => size >= 2f && float.IsInteger(size)))))
                   .Apply(static (type, domain, _, _, _, length) => (Type: type, Domain: domain.IfNone(s_unitDomain), Length: length)).As()
               from blocks in Blocks(text.Span[(begin + TableBegin.Length)..].ToString())
               let block = fun((string name, Int128 count) => blocks.Find(name).Filter(values => values.Length == count).ToFin(Fault.Of(ImagingReason.Miscounted, (name, count))))
               from table in (stated.Type, stated.Length) switch {
                   ("C", [var length]) => block("RGB", (int)length).Bind(values => Curve(Rows(values.Length, (row, _) => values[row]), stated.Domain)),
                   ("RGB", [var length]) => Seq("R", "G", "B").Traverse(name => block(name, (int)length)).As()
                       .Bind(channels => Curve(Rows((int)length, (row, channel) => channels[channel][row]), stated.Domain)),
                   ("3D", [var size]) => block("3D", 3 * Cubed((int)size)).Bind(values => Lattice((int)size, values, stated.Domain)),
                   ("3D+1D", [var size, var length]) =>
                       from shaper in block("PRE", (int)length).Bind(values => Curve(Rows(values.Length, (row, _) => values[row]), stated.Domain))
                       from lattice in block("3D", 3 * Cubed((int)size)).Bind(values => Lattice((int)size, values, s_unitDomain))
                       select ColorTransform.Of([shaper, lattice]),
                   _ => Fault.Of(ImagingReason.Unsupported, (stated.Type, stated.Length.Length)),
               }
               select table;

        static Fin<HashMap<string, float[]>> Blocks(string body)
            => toSeq(body.Split('}', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries))
                .FoldM(HashMap<string, float[]>(), static (held, block) => (block.Split('{') is [var name, var values]
                        ? Numbers(values).Map(numbers => (Name: name.Trim() is { Length: > 0 } stated ? stated.ToUpperInvariant() : "3D", Numbers: numbers)) : None)
                    .Filter(row => !held.ContainsKey(row.Name)).ToFin(Fault.Of(ImagingReason.Malformed, TableBegin)).Map(row => held.Add(row.Name, row.Numbers))).As();
    }

    private static Option<Seq<Section>> RenderHoudini(ColorTransform table, string name) {
        return from parts in Parts(table)
               where parts.Lattice.ForAll(static lattice => (lattice.DomainMinimum, lattice.DomainMaximum) == s_unitDomain)
                   && parts.Curve.ForAll(curve => Uniform(curve.DomainMinimum, curve.DomainMaximum) && (parts.Lattice.IsNone || Neutral(curve)))
               let range = parts.Curve.Map(static curve => (Low: curve.DomainMinimum.X, High: curve.DomainMaximum.X)).IfNone((0f, 1f))
               let form = (parts.Curve.IsSome, parts.Lattice.IsSome) switch {
                   (true, true) => (Version: 3, Type: "3D+1D"),
                   (_, true) => (Version: 2, Type: "3D"),
                   _ => (Version: 1, Type: parts.Curve.Exists(Neutral) ? "C" : "RGB"),
               }
               let lengths = parts.Lattice.Map(static lattice => lattice.Size).ToSeq() + parts.Curve.Map(static curve => curve.Length).ToSeq()
               let head = string.Create(CultureInfo.InvariantCulture,
                   $"{Version}\t{form.Version}\nFormat\tany\n{TableType}\t{form.Type}\n{From}\t{range.Low} {range.High}\nTo\t0 1\nBlack\t0\nWhite\t1\n{Length}\t{string.Join(' ', lengths)}\n{TableBegin}\n")
               let curves = parts.Curve.ToSeq().Bind(curve => (parts.Lattice.IsSome, Neutral(curve)) switch {
                   (true, _) => Block("Pre", curve, 0),
                   (_, true) => Block("RGB", curve, 0),
                   _ => Block("R", curve, 0) + Block("G", curve, 1) + Block("B", curve, 2),
               })
               let cube = parts.Lattice.ToSeq().Bind(lattice => Seq(Section.Of(parts.Curve.IsSome ? "3D {\n" : "{\n", lattice), new Section("}\n")))
               select new Section(head).Cons(curves + cube);

        static Seq<Section> Block(string name, Lut1D curve, int channel) => Seq(new Section($"{name} {{\n", curve.Length, 1, at => curve.Data[3 * at + channel]), new Section("}\n"));
    }

    // --- [DISCREET]

    private static Fin<ColorTransform> ParseDiscreet(Memory<char> text)
        => from scan in Scan.Of(text, [TableBegin])
           from stated in scan.Stated(TableBegin, static value => value.Split([' ', '\t'], StringSplitOptions.RemoveEmptyEntries) switch {
               [var tables, var length] => Shaped(tables, length, None),
               [var tables, var length, var depth] => Coded(depth).Bind(codes => Shaped(tables, length, Some(codes))),
               _ => None,
           })
           let shape = stated.IfNone((Tables: 1, Length: 256, Codes: Option<(int Count, bool Half)>.None))
           from rows in scan.Table(0, 1, (Int128)shape.Tables * shape.Length)
           let peak = TensorPrimitives.Max(rows)
           from whole in Fault.Unless(TensorPrimitives.IsIntegerAll(rows) && TensorPrimitives.Min(rows) >= 0f && peak <= ushort.MaxValue, ImagingReason.Malformed, peak)
           let sized = shape.Length is 256 or 1024 or 4096 ? shape.Length : ushort.MaxValue + 1
           let codes = shape.Codes.IfNone(() => peak < sized ? (sized, false) : (ushort.MaxValue + 1, peak <= BitConverter.HalfToUInt16Bits(Half.MaxValue)))
           from curve in Curve(Rows(shape.Length, (row, channel) => rows[(shape.Tables is 1 ? 0 : channel) * shape.Length + row] switch {
               var code when codes.Half => (float)BitConverter.UInt16BitsToHalf((ushort)code),
               var code => code / (codes.Count - 1f),
           }), s_unitDomain, halfDomain: shape.Length > ushort.MaxValue)
           select curve;

    private static Option<(int Tables, int Length, Option<(int Count, bool Half)> Codes)> Shaped(string tables, string length, Option<(int Count, bool Half)> codes)
        => from count in Single<int>(tables).Filter(static held => held is 1 or 3 or 4)
           from entries in Single<int>(length).Filter(static held => held is >= 2 and <= ushort.MaxValue + 1)
           select (count, entries, codes);

    private static Option<(int Count, bool Half)> Coded(string depth)
        => Single<int>(depth.TrimEnd('f', 'F')).Filter(static count => count is 256 or 1024 or 4096 or ushort.MaxValue + 1)
            .Map(count => (count, count > ushort.MaxValue && depth[^1] is 'f' or 'F'));

    private static Option<Seq<Section>> RenderDiscreet(ColorTransform table, string name)
        => from curve in table.Steps is [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table: var held }] ? Some(held) : None
           where curve.HalfDomain || (curve.Length is 256 or 1024 or 4096 && (curve.DomainMinimum, curve.DomainMaximum) == s_unitDomain)
           let half = curve.Data.ContainsAnyExceptInRange(0f, 1f)
           select Seq(new Section(string.Create(CultureInfo.InvariantCulture, $"{TableBegin} 3 {curve.Length} {ushort.MaxValue + 1}{(half ? "f" : "")}\n\n"), 3 * curve.Length, 1,
               at => curve.Data[at % curve.Length * 3 + at / curve.Length] switch {
                   var value when half => BitConverter.HalfToUInt16Bits((Half)value),
                   var value => float.Round(value * ushort.MaxValue, MidpointRounding.AwayFromZero),
               }));

    // --- [IMAGES]

    private static LutFormat Lookup(string key, Func<int, Option<int>> width, Func<int, int, int> run)
        => new(key, ImageFormat.Png.Extension,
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
                    .Bind(frame => new PictureFile.Raster(frame, ImageFormat.Png, OutputDepth.UInt16) { Alpha = false }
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

    // --- [TABLES]

    private static Option<(Option<Lut1D> Curve, Option<Lut3D> Lattice)> Parts(ColorTransform table)
        => table.Steps switch {
            [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table: { HalfDomain: false } curve }] => (Some(curve), Option<Lut3D>.None),
            [ColorTransform.Cube { KeptTone: 0f, KeptColor: 0f, Lattice: var lattice }] => (Option<Lut1D>.None, Some(lattice)),
            [ColorTransform.ChannelCurve { Inversion.IsNone: true, HueAdjust: false, Table: { HalfDomain: false } curve },
                ColorTransform.Cube { KeptTone: 0f, KeptColor: 0f, Lattice: var lattice }]
                => (Some(curve), Some(lattice)),
            _ => None,
        };

    private static Option<Lut3D> UnitLattice(ColorTransform table)
        => Parts(table).Filter(static parts => parts.Curve.IsNone).Bind(static parts => parts.Lattice).Filter(static lattice => (lattice.DomainMinimum, lattice.DomainMaximum) == s_unitDomain);

    internal static Fin<ColorTransform> Curve(ReadOnlyMemory<float> rows, (Vector3 Low, Vector3 High) domain, bool halfDomain = false, bool hueAdjust = false)
        => Lut1D.From(rows, domain.Low, domain.High, halfDomain).Map(curve => (ColorTransform)new ColorTransform.ChannelCurve(curve, hueAdjust));

    internal static Fin<ColorTransform> Lattice(int size, ReadOnlyMemory<float> rows, (Vector3 Low, Vector3 High) domain,
        LutInterpolation interpolation = LutInterpolation.Tetrahedral)
        => ColorTransform.Cube.From(size, rows, domain.Low, domain.High, interpolation).Map(static ColorTransform (cube) => cube);

    internal static Int128 Cubed(int size) => (Int128)size * size * size;

    private static Option<int> Edge(long count) => Some(int.CreateSaturating(double.Round(double.Cbrt(count), MidpointRounding.ToEven))).Filter(edge => edge >= 2 && Cubed(edge) == count);

    internal static Option<int> Sized(ReadOnlySpan<float> row, int axes)
        => row is [>= 2f and var size, ..] && row.Length == axes && !row.ContainsAnyExcept(size) && float.IsInteger(size) ? Some(int.CreateSaturating(size)) : None;

    private static bool Neutral(Lut1D curve) => Enumerable.Range(0, curve.Length).All(row => curve.Data.Slice(3 * row, 3) is [var red, var green, var blue] && red == green && red == blue);

    internal static bool Uniform(Vector3 minimum, Vector3 maximum) => minimum == new Vector3(minimum.X) && maximum == new Vector3(maximum.X);

    internal static Vector3 Across<T>(Seq<T> channels, Func<T, float> channel) => new(channel(channels[0]), channel(channels[1]), channel(channels[2]));

    internal static float[] Rows(int length, Func<int, int, float> value) => [.. Enumerable.Range(0, 3 * length).Select(at => value(at / 3, at % 3))];

    internal static float[] Transposed(ReadOnlySpan<float> values, int edge, float scale = 1f) {
        float[] reordered = GC.AllocateUninitializedArray<float>(values.Length);
        ReadOnlyTensorSpan<Vector3> cube = new(MemoryMarshal.Cast<float, Vector3>(values), [edge, edge, edge], [1, edge, (nint)edge * edge]);
        cube.FlattenTo(MemoryMarshal.Cast<float, Vector3>(reordered.AsSpan()));
        return scale is 1f ? reordered : Scaled(reordered, scale);
    }

    // --- [TEXT]

    private static LutFormat Text(string key, Func<Memory<char>, Fin<ColorTransform>> parse, Func<ColorTransform, string, Option<Seq<Section>>> render, bool shaped = false,
        Option<string> extension = default)
        => new(key, extension.IfNone($".{key}"),
            bytes => {
                using StreamReader reader = new(bytes.AsStream());
                using MemoryOwner<char> text = MemoryOwner<char>.Allocate(bytes.Length);
                return parse(text.Memory[..reader.ReadBlock(text.Span)]);
            },
            (table, name, _) => Written(render(table, name.ReplaceLineEndings(" ")), key, static (sections, stream) => Section.Written(sections, (text, token) => stream.WriteAsync(text, token))), shaped);

    private static string Bounded(Option<string> range, Vector3 minimum, Vector3 maximum)
        => (minimum, maximum) == s_unitDomain ? "" : range.Match(
            Some: keyword => string.Create(CultureInfo.InvariantCulture, $"{keyword} {minimum.X} {maximum.X}\n"),
            None: () => $"{DomainMin} {Spaced(minimum)}\n{DomainMax} {Spaced(maximum)}\n");
}
