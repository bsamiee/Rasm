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

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record TiffLayout(PixelExtent Extent, Size Cell, int Bytes, int Stride, int Interleaved, int Planes, Seq<(int Sample, int Component)> Lanes, AlphaConvention Alpha) {
    public static Fin<TiffLayout> Of(Tiff tiff, string path, bool values) {
        (int samples, Photometric photometric) = (tiff.Field(TiffTag.SAMPLESPERPIXEL), (Photometric)tiff.Field(TiffTag.PHOTOMETRIC));
        bool separate = (PlanarConfig)tiff.Field(TiffTag.PLANARCONFIG) is PlanarConfig.SEPARATE;
        return
            from extent in TiffFiles.Extent(tiff)
            let tiled = tiff.IsTiled()
            let bytes = tiled ? tiff.TileSize() : tiff.StripSize()
            let stride = tiled ? tiff.TileRowSize() : tiff.ScanlineSize()
            let cell = tiled ? new Size(tiff.Field(TiffTag.TILEWIDTH), tiff.Field(TiffTag.TILELENGTH)) : new Size(extent.Width, bytes / int.Max(stride, 1))
            from sized in Fault.Unless(cell is { Width: > 0, Height: > 0 } && bytes > 0, ImagingReason.Refused, path)
            from colors in (photometric, samples) switch {
                (Photometric.RGB or (Photometric)TiffPhotometricInterpretation.LinearRaw, >= 3) => Fin.Succ(3),
                (Photometric.MINISBLACK, >= 1) => 1,
                _ => Fault.Of(ImagingReason.Unsupported, (path, photometric, samples)),
            }
            let alpha = TiffFiles.AlphaSample(tiff, samples).Filter(held => held.Sample >= colors)
            let fourth = values && samples > colors ? Some(colors) : alpha.Map(static held => held.Sample)
            select new TiffLayout(
                extent, cell, bytes, stride, separate ? 1 : samples, separate ? samples : 1,
                Seq(0, 1, 2).Map(component => (Sample: component % colors, Component: component)) + fourth.Map(static sample => (Sample: sample, Component: 3)).ToSeq(),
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

file sealed class BorrowedTiffStream : TiffStream {
    public override void Close(object clientData) { }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TiffFiles {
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

    extension(Tiff tiff) {
        internal int Field(TiffTag tag) => tiff.GetFieldDefaulted(tag)[0].ToInt();
    }

    // --- [READING]

    internal static IO<Tiff> Opened(Stream stream, string name, string mode)
        => use(IO.lift(() => Optional(Tiff.ClientOpen(name, mode, stream, s_stream)).ToFin(Fault.Of(ImagingReason.Refused, name))));

    internal static Fin<PixelExtent> Extent(Tiff tiff)
        => PixelExtent.Validated(tiff.Field(TiffTag.IMAGEWIDTH), tiff.Field(TiffTag.IMAGELENGTH));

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
                .Bind(resolution => FileMetadata.DotsPerInch(resolution[0].ToDouble(), tiff.Field(TiffTag.RESOLUTIONUNIT)))
            let dated = FileMetadata.Stamped(Text(tiff, TiffTag.DATETIME), Text(tiff, s_zone))
            let original = tiff.GetField(TiffTag.EXIFIFD) is [var directory] && tiff.ReadEXIFDirectory(directory.ToLong())
                ? FileMetadata.Stamped(Text(tiff, TiffTag.EXIF_DATETIMEORIGINAL), Text(tiff, (TiffTag)(ushort)ExifTag.OffsetTimeOriginal)) : None
            select new FileMetadata(software, original | dated, density, Map<string, string>().AddOrUpdateRange(fields))).Bracket();

    private static Option<string> Text(Tiff tiff, TiffTag tag)
        => Optional(tiff.GetField(tag)).Map(static field => {
            ReadOnlySpan<byte> bytes = field[^1].GetBytes().AsSpan().TrimEnd((byte)0);
            return (Utf8.IsValid(bytes) ? Encoding.UTF8 : Encoding.Latin1).GetString(bytes);
        });

    internal static IO<PixelFrame> Decoded(Stream stream, string path, bool values = false)
        => Opened(stream, path, "r").Bind(tiff => {
            int samples = tiff.Field(TiffTag.SAMPLESPERPIXEL);
            AlphaConvention alpha = AlphaSample(tiff, samples).IsSome ? AlphaConvention.Straight : AlphaConvention.Opaque;
            IO<PixelFrame> sampled = Pixels(tiff, path, values).Bind(held => held.Match(Some: IO.pure, None: () => ImageFile.Converted(stream, path, alpha)));
            IO<PixelFrame> decoded = ImageFile.Decoded(stream, path, alpha, values);
            return ((SampleFormat)tiff.Field(TiffTag.SAMPLEFORMAT), values) switch {
                (SampleFormat.IEEEFP, _) => sampled,
                (SampleFormat.UINT, true) => sampled | @catch(static error => error.HasReason(ImagingReason.Unsupported), _ => decoded),
                _ => decoded | @catch(ImageFile.Thrown, _ => sampled),
            };
        }).Bracket();

    internal static Option<(int Sample, AlphaConvention Convention)> AlphaSample(Tiff tiff, int samples)
        => tiff.GetField(TiffTag.EXTRASAMPLES) is [_, { Value: ExtraSample[] extras }] && extras.Length <= samples
            ? toSeq(extras).Map(static (kind, index) => (Kind: kind, Index: index))
                .Find(static held => held.Kind is ExtraSample.ASSOCALPHA or ExtraSample.UNASSALPHA)
                .Map(held => (samples - extras.Length + held.Index, held.Kind is ExtraSample.ASSOCALPHA ? AlphaConvention.Associated : AlphaConvention.Straight))
            : None;

    internal static IO<Option<PixelFrame>> Pixels(Tiff tiff, string path, bool values = false)
        => from layout in IO.lift(TiffLayout.Of(tiff, path, values))
           let format = (SampleFormat)tiff.Field(TiffTag.SAMPLEFORMAT)
           let bits = tiff.Field(TiffTag.BITSPERSAMPLE)
           let content = values ? Some<PixelContent>(new PixelContent.Values()) : EncodingOf(tiff).Map<PixelContent>(held => new PixelContent.Colors(layout.Alpha, Some(held)))
           from frame in content.Traverse(held => PixelFrame.Filled(layout.Extent, held, canvas =>
               (format, bits) switch {
                   (SampleFormat.UINT, 8) => layout.Read(tiff, canvas, static (row, samples) => Decoded<byte>(row, samples, byte.MaxValue)),
                   (SampleFormat.UINT, 16) => layout.Read(tiff, canvas, static (row, samples) => Decoded<ushort>(row, samples, ushort.MaxValue)),
                   (SampleFormat.UINT, 32) => layout.Read(tiff, canvas, static (row, samples) => Decoded<uint>(row, samples, uint.MaxValue)),
                   (SampleFormat.IEEEFP, 16) => layout.Read(tiff, canvas, static (row, samples) => Decoded<Half>(row, samples)),
                   (SampleFormat.IEEEFP, 32) => layout.Read(tiff, canvas, static (row, samples) => Decoded<float>(row, samples)),
                   (SampleFormat.IEEEFP, 64) => layout.Read(tiff, canvas, static (row, samples) => Decoded<double>(row, samples)),
                   _ => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, (path, format, bits))),
               })).As()
           from oriented in frame.Traverse(held => Oriented(held, (ushort)tiff.Field(TiffTag.ORIENTATION))).As()
           select oriented;

    internal static Option<ColorEncoding> EncodingOf(Tiff tiff)
        => (tiff.GetField(TiffTag.ICCPROFILE), (Photometric)tiff.Field(TiffTag.PHOTOMETRIC)) switch {
            ([_, var bytes], _) => ColorEncoding.Of(new IccProfile(bytes.GetBytes())),
            (_, (Photometric)TiffPhotometricInterpretation.LinearRaw)
                => (tiff.GetField(TiffTag.COLORMATRIX1), tiff.GetField(TiffTag.ASSHOTNEUTRAL), tiff.GetField(TiffTag.CALIBRATIONILLUMINANT1)) switch {
                    ([_, var stated], [_, var neutral], [var illuminant]) when illuminant.ToShort() == CalibrationD65
                        && stated.ToFloatArray() is { Length: 9 } rows && neutral.ToFloatArray() is { Length: 3 } balance
                        => ColorTransform.Affine.Inverted(Gamut.Homogeneous(rows, 3)).Bind(camera => Gamut.Of(camera, Vector3.Transform(new Vector3(balance), camera))).ToOption()
                            .Map(ColorEncoding.Linear),
                    _ => None,
                },
            _ => Some((SampleFormat)tiff.Field(TiffTag.SAMPLEFORMAT) is SampleFormat.IEEEFP ? ColorEncoding.Linear(Gamut.StandardRgb) : ColorEncoding.Srgb),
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

    // --- [WRITING]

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
                .. Stated(TiffTag.BASELINEEXPOSURE, file.Exposure),
                .. Stated(TiffTag.EXIF_FOCALLENGTH, file.FocalLength.Map(static focal => (float)focal.Millimeters)),
                .. Stated(TiffTag.EXIF_FNUMBER, file.Aperture),
            ]));

    private static Seq<(TiffTag Tag, object[] Values)> Stated<T>(TiffTag tag, Option<T> value) where T : notnull => value.Map(held => (tag, new object[] { held })).ToSeq();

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
            .. Stated(TiffTag.SOFTWARE, metadata.Software),
            .. Stated(TiffTag.DATETIME, metadata.Stamp),
            .. Stated(s_zone, metadata.Zone),
            .. Stated(TiffTag.XRESOLUTION, metadata.Density.Map(static density => (float)density)),
            .. Stated(TiffTag.YRESOLUTION, metadata.Density.Map(static density => (float)density)),
            .. Stated(TiffTag.RESOLUTIONUNIT, metadata.Density.Map(static _ => ResUnit.INCH)),
            (TiffTag.COMPRESSION, [compression]),
            .. compression is Compression.NONE ? [] : Seq((TiffTag.PREDICTOR, new object[] { depth.Predictor })),
            .. fields,
        ];
        long line = ((long)frame.Extent.Width * channels * depth.Bits + 7) / 8;
        long stored = line * frame.Extent.Height * 65 / 64
            + fields.AsEnumerable().SelectMany(static field => field.Values).OfType<byte[]>().Sum(static long (byte[] bytes) => bytes.Length) + (1L << 20);
        return (from description in IO.lift(metadata.Description)
                from tiff in Opened(stream, nameof(Tiff), stored > uint.MaxValue ? "w8" : "w")
                from described in IO.lift((directory + Stated(TiffTag.IMAGEDESCRIPTION, description.Map(static text => Encoding.Latin1.GetString(Encoding.UTF8.GetBytes(text)))))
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
                            coded.Write((compression is Compression.NONE ? encoded.Memory : depth.Predicted(encoded.Memory, channels, scratch.Memory)).Span);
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
