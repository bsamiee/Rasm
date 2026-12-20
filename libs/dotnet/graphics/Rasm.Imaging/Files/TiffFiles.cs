using System.Drawing;
using System.IO.Compression;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Unicode;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp.Formats.Tiff.Constants;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;
using Wacton.Unicolour;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

file sealed record TiffLayout(PixelExtent Extent, Size Cell, int Bytes, int Stride, int Interleaved, int Planes, Seq<(int Sample, int Component)> Lanes, AlphaConvention Alpha) {
    public static Fin<TiffLayout> Of(Tiff tiff, string path) {
        int Field(TiffTag tag) => tiff.GetFieldDefaulted(tag)[0].ToInt();
        (int samples, Photometric photometric) = (Field(TiffTag.SAMPLESPERPIXEL), (Photometric)Field(TiffTag.PHOTOMETRIC));
        bool separate = (PlanarConfig)Field(TiffTag.PLANARCONFIG) is PlanarConfig.SEPARATE;
        return
            from extent in TiffFiles.Extent(tiff)
            let tiled = tiff.IsTiled()
            let bytes = tiled ? tiff.TileSize() : tiff.StripSize()
            let stride = tiled ? tiff.TileRowSize() : tiff.ScanlineSize()
            let cell = tiled ? new Size(Field(TiffTag.TILEWIDTH), Field(TiffTag.TILELENGTH)) : new Size(extent.Width, bytes / int.Max(stride, 1))
            from sized in Fault.Unless(cell is { Width: > 0, Height: > 0 } && bytes > 0, ImagingReason.Refused, path)
            from colors in (photometric, samples) switch {
                (Photometric.RGB or (Photometric)TiffPhotometricInterpretation.LinearRaw, >= 3) => Fin.Succ(3),
                (Photometric.MINISBLACK, >= 1) => 1,
                _ => Fault.Of(ImagingReason.Unsupported, (path, photometric, samples)),
            }
            let alpha = TiffFiles.AlphaSample(tiff, samples).Filter(held => held.Sample >= colors)
            select new TiffLayout(
                extent, cell, bytes, stride, separate ? 1 : samples, separate ? samples : 1,
                Seq(0, 1, 2).Map(component => (Sample: component % colors, Component: component)) + alpha.Map(static held => (held.Sample, Component: 3)).ToSeq(),
                alpha.Map(static held => held.Convention).IfNone(AlphaConvention.Opaque));
    }

    internal IO<Unit> Read(Tiff tiff, Memory2D<Vector4> canvas, Action<ReadOnlySpan<byte>, Span<float>> decode)
        => IO.lift(Fin<Unit> (environment) => {
            using MemoryOwner<byte> bytes = MemoryOwner<byte>.Allocate(Bytes);
            using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(checked(Cell.Width * Interleaved));
            ArraySegment<byte> buffer = bytes.DangerousGetArray();
            bool tiled = tiff.IsTiled();
            canvas.Span.Fill(Vector4.UnitW);
            return (from plane in Enumerable.Range(0, Planes)
                    let lanes = Lanes.Filter(lane => lane.Sample / Interleaved == plane).Strict()
                    where !lanes.IsEmpty
                    from top in Enumerable.Sequence(0, canvas.Height - 1, Cell.Height)
                    from left in Enumerable.Sequence(0, canvas.Width - 1, Cell.Width)
                    select Block((short)plane, lanes, top, left)).FirstOrDefault(static result => result.IsFail, unit);

            Fin<Unit> Block(short plane, Seq<(int Sample, int Component)> lanes, int top, int left) {
                environment.Token.ThrowIfCancellationRequested();
                int width = int.Min(Cell.Width, canvas.Width - left);
                int height = int.Min(Cell.Height, canvas.Height - top);
                int read = tiled
                    ? tiff.ReadEncodedTile(tiff.ComputeTile(left, top, 0, plane), buffer.Array, buffer.Offset, buffer.Count)
                    : tiff.ReadEncodedStrip(tiff.ComputeStrip(top, plane), buffer.Array, buffer.Offset, buffer.Count);
                return Fault.Unless(read >= (long)Stride * height, ImagingReason.Refused, (plane, top, left, read)).Map(_ =>
                    Range(0, height).Iter(row => {
                        decode(bytes.Span.Slice(row * Stride, Stride), samples.Span);
                        _ = lanes.Iter(lane => samples.Span[..(width * Interleaved)].AsSpan2D(width, Interleaved).GetColumn(lane.Sample % Interleaved)
                            .CopyTo(MemoryMarshal.Cast<Vector4, float>(canvas.Span.GetRowSpan(top + row).Slice(left, width)).AsSpan2D(width, 4).GetColumn(lane.Component)));
                    }));
            }
        });
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class BorrowedTiffStream : TiffStream {
    public override void Close(object clientData) { }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TiffFiles {

    // --- [CASES]

    private const short CalibrationD65 = 21;
    private static readonly TiffTag s_zone = (TiffTag)(ushort)ExifTag.OffsetTime;
    private static readonly float[] s_neutral = [1f, 1f, 1f];
    private static readonly TiffFieldInfo[] s_fields = [
        new(s_zone, TiffFieldInfo.Variable, TiffFieldInfo.Variable, TiffType.ASCII, FieldBit.Custom, okToChange: true, passCount: false, nameof(ExifTag.OffsetTime)),
        new(TiffTag.EXIF_FNUMBER, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, nameof(ExifTag.FNumber)),
        new(TiffTag.EXIF_FOCALLENGTH, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, nameof(ExifTag.FocalLength)),
        Documents.SourceField,
    ];
    private static readonly Tiff.TiffExtendProc? s_previous = Tiff.SetTagExtender(Extend);
    private static readonly TiffStream s_stream = new BorrowedTiffStream();

    public static IO<Unit> Written(ImageFile.Tiff file, FileMetadata metadata, Stream stream)
        => IO.lift(RgbFields(file.Frame.Content.Encoding, metadata))
            .Bind(fields => Strips(stream, file.Frame, file.Depth, file.Alpha ? 4 : 3, Compression.ADOBE_DEFLATE, metadata, fields));

    public static IO<Unit> Written(ImageFile.Dng file, FileMetadata metadata, Stream stream)
        => IO.lift((
                Fault.Unless(
                    file.Exposure.ForAll(static stops => float.Abs(stops) < int.MaxValue)
                        && file.FocalLength.ForAll(static focal => (double)focal.Millimeters is >= 0d and < int.MaxValue)
                        && file.Aperture.ForAll(static stop => stop is >= 0f and < int.MaxValue),
                    ImagingReason.Range, (file.Exposure, file.FocalLength, file.Aperture)),
                file.Frame.Content.Encoding.Filter(static encoding => encoding.Transfer is Transfer.Linear).Map(static encoding => encoding.Gamut)
                    .ToFin(Fault.Of(ImagingReason.Unsupported, file.Frame.Content)))
                .Apply(static (_, gamut) => gamut).As())
            .Bind(gamut => Strips(stream, file.Frame, OutputDepth.Float32, 3, Compression.NONE, metadata, [
                (TiffTag.SUBFILETYPE, [0]),
                (TiffTag.PHOTOMETRIC, [(Photometric)TiffPhotometricInterpretation.LinearRaw]),
                (TiffTag.UNIQUECAMERAMODEL, [file.CameraModel]),
                .. Seq(TiffTag.DNGVERSION, TiffTag.DNGBACKWARDVERSION).Map(static tag => (tag, new object[] { new byte[] { 1, 4, 0, 0 } })),
                (TiffTag.COLORMATRIX1, [9, Enumerable.Range(0, 9).Select(at => gamut.FromXyz[at % 3, at / 3]).ToArray()]),
                (TiffTag.CALIBRATIONILLUMINANT1, [CalibrationD65]),
                (TiffTag.ASSHOTNEUTRAL, [3, s_neutral]),
                .. file.Exposure.Map(static stops => (TiffTag.BASELINEEXPOSURE, new object[] { stops })).ToSeq(),
                .. file.FocalLength.Map(static focal => (TiffTag.EXIF_FOCALLENGTH, new object[] { (float)focal.Millimeters })).ToSeq(),
                .. file.Aperture.Map(static stop => (TiffTag.EXIF_FNUMBER, new object[] { stop })).ToSeq(),
            ]));

    // --- [DIRECTORIES]

    internal static IO<Tiff> Opened(Stream stream, string name, string mode)
        => use(IO.lift(() => Optional(Tiff.ClientOpen(name, mode, stream, s_stream)).ToFin(Fault.Of(ImagingReason.Refused, name))));

    internal static Fin<PixelExtent> Extent(Tiff tiff)
        => PixelExtent.Validated(tiff.GetFieldDefaulted(TiffTag.IMAGEWIDTH)[0].ToInt(), tiff.GetFieldDefaulted(TiffTag.IMAGELENGTH)[0].ToInt());

    private static void Extend(Tiff tiff) {
        s_previous?.Invoke(tiff);
        _ = when(tiff.GetStream() is BorrowedTiffStream, IO.lift(() => tiff.MergeFieldInfo(s_fields, s_fields.Length))).Run();
    }

    internal static IO<FileMetadata> Described(Stream stream, string path)
        => (from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
            from tiff in Opened(stream, path, "r")
            let software = Text(tiff, TiffTag.SOFTWARE)
            let fields = Text(tiff, TiffTag.IMAGEDESCRIPTION).ToSeq().Bind(FileMetadata.Fielded)
            let density = Optional(tiff.GetField(TiffTag.XRESOLUTION))
                .Bind(resolution => FileMetadata.DotsPerInch(resolution[0].ToDouble(), tiff.GetFieldDefaulted(TiffTag.RESOLUTIONUNIT)[0].ToInt()))
            let dated = FileMetadata.Stamped(Text(tiff, TiffTag.DATETIME), Text(tiff, s_zone))
            let original = tiff.GetField(TiffTag.EXIFIFD) is [var directory] && tiff.ReadEXIFDirectory(directory.ToLong())
                ? FileMetadata.Stamped(Text(tiff, TiffTag.EXIF_DATETIMEORIGINAL), Text(tiff, (TiffTag)(ushort)ExifTag.OffsetTimeOriginal)) : None
            select new FileMetadata(software, original | dated, density, Map<string, string>().AddOrUpdateRange(fields))).Bracket();

    private static Option<string> Text(Tiff tiff, TiffTag tag)
        => Optional(tiff.GetField(tag)).Map(static field => {
            ReadOnlySpan<byte> bytes = field[^1].GetBytes().AsSpan().TrimEnd((byte)0);
            return (Utf8.IsValid(bytes) ? Encoding.UTF8 : Encoding.Latin1).GetString(bytes);
        });

    // --- [SAMPLES]

    internal static IO<PixelFrame> Decoded(Stream stream, string path)
        => Opened(stream, path, "r").Bind(tiff => {
            int samples = tiff.GetFieldDefaulted(TiffTag.SAMPLESPERPIXEL)[0].ToInt();
            AlphaConvention alpha = AlphaSample(tiff, samples).IsSome ? AlphaConvention.Straight : AlphaConvention.Opaque;
            IO<PixelFrame> sampled = Pixels(tiff, path).Bind(held => held.Match(Some: IO.pure, None: () => ImageFile.Converted(stream, path, alpha)));
            return (SampleFormat)tiff.GetFieldDefaulted(TiffTag.SAMPLEFORMAT)[0].ToInt() switch {
                SampleFormat.IEEEFP => sampled,
                _ => ImageFile.Decoded(stream, path, alpha) | @catch(static error => error.IsExceptional && !error.HasException<OperationCanceledException>(), _ => sampled),
            };
        }).Bracket();

    internal static Option<(int Sample, AlphaConvention Convention)> AlphaSample(Tiff tiff, int samples)
        => tiff.GetField(TiffTag.EXTRASAMPLES) is [_, { Value: ExtraSample[] extras }] && extras.Length <= samples
            ? toSeq(extras).Map(static (kind, index) => (Kind: kind, Index: index))
                .Find(static held => held.Kind is ExtraSample.ASSOCALPHA or ExtraSample.UNASSALPHA)
                .Map(held => (samples - extras.Length + held.Index, held.Kind is ExtraSample.ASSOCALPHA ? AlphaConvention.Associated : AlphaConvention.Straight))
            : None;

    internal static IO<Option<PixelFrame>> Pixels(Tiff tiff, string path)
        => from layout in IO.lift(TiffLayout.Of(tiff, path))
           let format = (SampleFormat)tiff.GetFieldDefaulted(TiffTag.SAMPLEFORMAT)[0].ToInt()
           let bits = tiff.GetFieldDefaulted(TiffTag.BITSPERSAMPLE)[0].ToInt()
           let encoding = EncodingOf(tiff)
           from frame in encoding.Traverse(held => PixelFrame.Filled(layout.Extent, new PixelContent.Colors(layout.Alpha, Some(held)), canvas =>
               (format, bits) switch {
                   (SampleFormat.UINT, 8) => layout.Read(tiff, canvas, static (row, samples) => Decoded<byte>(row, samples, byte.MaxValue)),
                   (SampleFormat.UINT, 16) => layout.Read(tiff, canvas, static (row, samples) => Decoded<ushort>(row, samples, ushort.MaxValue)),
                   (SampleFormat.IEEEFP, 16) => layout.Read(tiff, canvas, static (row, samples) => Decoded<Half>(row, samples)),
                   (SampleFormat.IEEEFP, 32) => layout.Read(tiff, canvas, static (row, samples) => Decoded<float>(row, samples)),
                   (SampleFormat.IEEEFP, 64) => layout.Read(tiff, canvas, static (row, samples) => Decoded<double>(row, samples)),
                   _ => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, (path, format, bits))),
               })).As()
           from oriented in frame.Traverse(held => Oriented(held, (ushort)tiff.GetFieldDefaulted(TiffTag.ORIENTATION)[0].ToInt())).As()
           select oriented;

    internal static Option<ColorEncoding> EncodingOf(Tiff tiff)
        => (tiff.GetField(TiffTag.ICCPROFILE), (Photometric)tiff.GetFieldDefaulted(TiffTag.PHOTOMETRIC)[0].ToInt()) switch {
            ([_, var bytes], _) => ColorEncoding.Of(new IccProfile(bytes.GetBytes())),
            (_, (Photometric)TiffPhotometricInterpretation.LinearRaw)
                => (tiff.GetField(TiffTag.COLORMATRIX1), tiff.GetField(TiffTag.ASSHOTNEUTRAL), tiff.GetField(TiffTag.CALIBRATIONILLUMINANT1)) switch {
                    ([_, var stated], [_, var neutral], [var illuminant]) when illuminant.ToShort() == CalibrationD65
                        && stated.ToFloatArray() is [var a, var b, var c, var d, var e, var f, var g, var h, var i] && neutral.ToFloatArray() is [var red, var green, var blue]
                        && Matrix4x4.Invert(new Matrix4x4(a, d, g, 0f, b, e, h, 0f, c, f, i, 0f, 0f, 0f, 0f, 1f), out Matrix4x4 camera)
                        && Seq(new Vector3(camera.M11, camera.M12, camera.M13), new Vector3(camera.M21, camera.M22, camera.M23), new Vector3(camera.M31, camera.M32, camera.M33),
                            Vector3.Transform(new Vector3(red, green, blue), camera)).Map(static xyz => new Unicolour(ColourSpace.Xyz, xyz.X, xyz.Y, xyz.Z).Chromaticity)
                            is [var redAxis, var greenAxis, var blueAxis, var white]
                        => Gamut.Of(redAxis, greenAxis, blueAxis, new WhitePoint(white.X, white.Y)).ToOption()
                            .Map(static gamut => new ColorEncoding(gamut, new Transfer.Linear())),
                    _ => None,
                },
            _ => Some((SampleFormat)tiff.GetFieldDefaulted(TiffTag.SAMPLEFORMAT)[0].ToInt() is SampleFormat.IEEEFP ? new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()) : ColorEncoding.Srgb),
        };

    private static IO<PixelFrame> Oriented(PixelFrame frame, ushort orientation)
        => orientation is ExifOrientationMode.Unknown or ExifOrientationMode.TopLeft
            ? IO.pure(frame)
            : (from image in use(() => SixLabors.ImageSharp.Image.LoadPixelData(MemoryMarshal.Cast<float, RgbaVector>(frame.Block), frame.Extent.Width, frame.Extent.Height))
               from described in IO.lift(() => {
                   image.Metadata.ExifProfile = new ExifProfile();
                   image.Metadata.ExifProfile.SetValue(ExifTag.Orientation, orientation);
               })
               from turned in ImageFile.Framed(image, frame.Content)
               select turned).Bracket();

    private static void Decoded<T>(ReadOnlySpan<byte> bytes, Span<float> samples, float maximum = 1f) where T : unmanaged, INumberBase<T> {
        TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(bytes)[..samples.Length], samples);
        Span<float> integers = maximum is 1f ? [] : samples;
        TensorPrimitives.Divide(integers, maximum, integers);
    }

    // --- [STRIPS]

    internal static Fin<Seq<(TiffTag Tag, object[] Values)>> RgbFields(Option<ColorEncoding> encoding, FileMetadata metadata)
        => encoding.Traverse(held => held.Icc(metadata.Created).ToFin(Fault.Of(ImagingReason.Unsupported, held))).As().Map(Seq<(TiffTag Tag, object[] Values)> (profile) =>
            [(TiffTag.PHOTOMETRIC, [Photometric.RGB]), .. profile.Map(static held => held.ToByteArray())
                .Map(static bytes => (TiffTag.ICCPROFILE, new object[] { bytes.Length, bytes })).ToSeq()]);

    internal static IO<Unit> Strips(
        Stream stream, PixelFrame frame, OutputDepth depth, int channels, Compression compression, FileMetadata metadata,
        Seq<(TiffTag Tag, object[] Values)> fields) {
        Seq<(TiffTag Tag, object[] Values)> directory = [
            (TiffTag.IMAGEWIDTH, [frame.Extent.Width]),
            (TiffTag.IMAGELENGTH, [frame.Extent.Height]),
            (TiffTag.BITSPERSAMPLE, [depth.Bits]),
            (TiffTag.SAMPLESPERPIXEL, [channels]),
            (TiffTag.SAMPLEFORMAT, [depth.Levels.IsSome ? SampleFormat.UINT : SampleFormat.IEEEFP]),
            (TiffTag.PLANARCONFIG, [PlanarConfig.CONTIG]),
            (TiffTag.ORIENTATION, [Orientation.TOPLEFT]),
            .. channels is 4 ? Seq((TiffTag.EXTRASAMPLES, new object[] { 1, new[] { (short)ExtraSample.UNASSALPHA } })) : [],
            .. metadata.Software.Map(static software => (TiffTag.SOFTWARE, new object[] { software })).ToSeq(),
            .. metadata.Stamp.Map(static stamp => (TiffTag.DATETIME, new object[] { stamp })).ToSeq(),
            .. metadata.Zone.Map(static zone => (s_zone, new object[] { zone })).ToSeq(),
            .. metadata.Density.ToSeq().Bind(static density => Seq(
                (TiffTag.XRESOLUTION, new object[] { (float)density }),
                (TiffTag.YRESOLUTION, new object[] { (float)density }),
                (TiffTag.RESOLUTIONUNIT, new object[] { ResUnit.INCH }))),
            (TiffTag.COMPRESSION, [compression]),
            .. compression is Compression.NONE ? [] : Seq((TiffTag.PREDICTOR, new object[] { depth.Predictor })),
            .. fields,
        ];
        long line = ((long)frame.Extent.Width * channels * depth.Bits + 7) / 8;
        long stored = line * frame.Extent.Height * 65 / 64
            + fields.AsEnumerable().SelectMany(static field => field.Values).OfType<byte[]>().Sum(static long (byte[] bytes) => bytes.Length) + (1L << 20);
        return (from description in IO.lift(metadata.Description)
                from tiff in Opened(stream, nameof(Tiff), stored > uint.MaxValue ? "w8" : "w")
                from described in IO.lift((directory
                        + description.Map(static text => (Tag: TiffTag.IMAGEDESCRIPTION, Values: new object[] { Encoding.Latin1.GetString(Encoding.UTF8.GetBytes(text)) })).ToSeq())
                    .TraverseM(field => Fault.Unless(tiff.SetField(field.Tag, field.Values), ImagingReason.Refused, field.Tag)).As())
                from sized in IO.lift(Fault.Unless(line == tiff.ScanlineSize(), ImagingReason.Oversize, (frame.Extent, depth, channels)))
                let rows = (int)long.Clamp((1 << 18) / line, 1, frame.Extent.Height)
                from stripped in IO.lift(Fault.Unless(tiff.SetField(TiffTag.ROWSPERSTRIP, rows), ImagingReason.Refused, TiffTag.ROWSPERSTRIP))
                from written in Kernels.Ordered(
                    (frame.Extent.Height + rows - 1) / rows,
                    (strip, destination) => {
                        using Stream coded = compression is Compression.NONE ? destination.AsStream() : new ZLibStream(destination.AsStream(), CompressionLevel.Optimal);
                        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(frame.Extent.Width * channels);
                        using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate((int)line);
                        using MemoryOwner<byte> scratch = MemoryOwner<byte>.Allocate(compression is Compression.NONE ? 0 : (int)line);
                        Range(strip * rows, int.Min(rows, frame.Extent.Height - strip * rows)).Iter(y => {
                            frame.Samples(y, samples.Span);
                            depth.Encode(samples.Span, encoded.Span);
                            Span<byte> row = (compression is Compression.NONE ? encoded.Memory : depth.Predicted(encoded.Memory, channels, scratch.Memory)).Span;
                            depth.ToLittleEndian(compression is Compression.NONE || depth.Predictor is Predictor.HORIZONTAL ? row : []);
                            coded.Write(row);
                        });
                    },
                    (strip, coded, _) => {
                        ArraySegment<byte> bytes = coded.DangerousGetArray();
                        return ValueTask.FromResult(Fault.Unless(tiff.WriteRawStrip(strip, bytes.Array, bytes.Offset, bytes.Count) >= 0, ImagingReason.Refused,
                            nameof(Tiff), strip));
                    })
                from flushed in IO.lift(() => Fault.Unless(tiff.Flush(), ImagingReason.Refused, frame.Extent))
                select flushed).Bracket();
    }
}
