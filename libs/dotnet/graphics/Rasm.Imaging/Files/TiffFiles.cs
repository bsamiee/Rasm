using System.Collections.Generic;
using System.ComponentModel;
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
using SixLabors.ImageSharp.Formats.Tiff;
using SixLabors.ImageSharp.Formats.Tiff.Constants;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;
using static BitMiracle.LibTiff.Classic.Compression;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record TiffLayout(PixelExtent Extent, Size Cell, int Bytes, int Stride, int Interleaved, int Planes, Seq<(int Sample, int Component)> Lanes, AlphaConvention Alpha) {
    public static Fin<TiffLayout> Of(Tiff tiff, string path, bool values, Option<int> plate) {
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
                _ when plate.IsSome => Fin.Succ(1),
                (Photometric.RGB or (Photometric)TiffPhotometricInterpretation.LinearRaw, >= 3) => 3,
                (Photometric.MINISBLACK, >= 1) => 1,
                _ => Fault.Of(ImagingReason.Unsupported, (path, photometric, samples)),
            }
            let first = plate.IfNone(0)
            let alpha = TiffFiles.AlphaSample(tiff, samples).Filter(held => plate.IsNone && held.Sample >= colors)
            let fourth = values && samples > colors ? Some(colors) : alpha.Map(static held => held.Sample)
            select new TiffLayout(
                extent, cell, bytes, stride, separate ? 1 : samples, separate ? samples : 1,
                Seq(0, 1, 2).Map(component => (Sample: first + component % colors, Component: component)) + fourth.Map(static sample => (Sample: sample, Component: 3)).ToSeq(),
                alpha.Map(static held => held.Convention).IfNone(AlphaConvention.Opaque));
    }

    internal IEnumerable<PixelDamage> Read(Tiff tiff, Rectangle region, Memory2D<Vector4> canvas, Action<ReadOnlySpan<byte>, Span<float>> decode, CancellationToken token) {
        using MemoryOwner<byte> bytes = MemoryOwner<byte>.Allocate(Bytes);
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(checked(Cell.Width * Interleaved));
        canvas.Span.Fill(Vector4.UnitW);
        foreach (PixelDamage damage in (
                from plane in Enumerable.Range(0, Planes)
                let lanes = Lanes.Filter(lane => lane.Sample / Interleaved == plane).Strict()
                where !lanes.IsEmpty
                from top in Enumerable.Sequence(region.Top / Cell.Height * Cell.Height, region.Bottom - 1, Cell.Height)
                from left in Enumerable.Sequence(region.Left / Cell.Width * Cell.Width, region.Right - 1, Cell.Width)
                select Block((short)plane, lanes, top, left)).SelectMany(static found => found.AsEnumerable()))
            yield return damage;

        Option<PixelDamage> Block(short plane, Seq<(int Sample, int Component)> lanes, int top, int left) {
            token.ThrowIfCancellationRequested();
            Rectangle held = Rectangle.Intersect(region, Rectangle.FromLTRB(left, top, int.Min(left + Cell.Width, Extent.Width), int.Min(top + Cell.Height, Extent.Height)));
            ArraySegment<byte> buffer = bytes.DangerousGetArray();
            int read = tiff.IsTiled()
                ? tiff.ReadEncodedTile(tiff.ComputeTile(left, top, 0, plane), buffer.Array, buffer.Offset, buffer.Count)
                : tiff.ReadEncodedStrip(tiff.ComputeStrip(top, plane), buffer.Array, buffer.Offset, buffer.Count);
            bool complete = read >= (long)Stride * (held.Bottom - top);
            Range(held.Top, held.Height).Iter(y => {
                if (complete) decode(bytes.Span.Slice((y - top) * Stride, Stride), samples.Span);
                else Line(y).Clear();
                _ = lanes.Filter(_ => complete).Iter(lane => samples.Span.Slice((held.Left - left) * Interleaved, held.Width * Interleaved).AsSpan2D(held.Width, Interleaved)
                    .GetColumn(lane.Sample % Interleaved).CopyTo(MemoryMarshal.Cast<Vector4, float>(Line(y)).AsSpan2D(held.Width, 4).GetColumn(lane.Component)));
            });
            return complete ? None : Some(new PixelDamage(held, Fault.Of(ImagingReason.Damaged, (plane, top, left, read))));

            Span<Vector4> Line(int y) => canvas.Span.GetRowSpan(y - region.Top).Slice(held.Left - region.Left, held.Width);
        }
    }
}

file sealed class BorrowedTiffStream(bool layered) : TiffStream {
    public bool Layered { get; } = layered;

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
    ];
    private static readonly TiffFieldInfo s_unread = new(Documents.SourceField.Tag, TiffFieldInfo.Variable2, TiffFieldInfo.Variable2, TiffType.UNDEFINED,
        FieldBit.Ignore, okToChange: true, passCount: true, nameof(ExifTag.ImageSourceData));
    private static readonly Tiff.TiffExtendProc? s_previous = Tiff.SetTagExtender(Extend);
    private static readonly TiffStream s_layered = new BorrowedTiffStream(layered: true);
    private static readonly TiffStream s_flat = new BorrowedTiffStream(layered: false);
    private static readonly TiffImageFormatDetector s_detector = new();
    private static readonly ImmutableArray<string> s_process = ["Cyan", "Magenta", "Yellow", "Black"];

    internal static int HeaderSize => s_detector.HeaderSize;

    internal static bool Detected(ReadOnlySpan<byte> header) => s_detector.TryDetectFormat(header, out _);

    extension(Tiff tiff) {
        internal int Field(TiffTag tag) => tiff.GetFieldDefaulted(tag)[0].ToInt();
    }

    // --- [READING]

    internal static IO<Tiff> Opened(Stream stream, string name, string mode, bool layered = true)
        => use(IO.lift(() => Optional(Tiff.ClientOpen(name, mode, stream, layered ? s_layered : s_flat)).ToFin(Fault.Of(ImagingReason.Refused, name))));

    internal static Fin<PixelExtent> Extent(Tiff tiff)
        => PixelExtent.Validated(tiff.Field(TiffTag.IMAGEWIDTH), tiff.Field(TiffTag.IMAGELENGTH));

    private static void Extend(Tiff tiff) {
        s_previous?.Invoke(tiff);
        TiffFieldInfo[] fields = tiff.GetStream() is BorrowedTiffStream { Layered: var layered } ? [.. s_fields, layered ? Documents.SourceField : s_unread] : [];
        tiff.MergeFieldInfo(fields, fields.Length);
    }

    internal static IO<OpenedImage> Image(ImageBytes bytes, string path, int page)
        => from tiff in Opened(PictureFile.Reader(bytes), path, "r", layered: false)
           from placed in IO.lift(() => Fault.Unless(page is >= 0 and <= short.MaxValue && Placed(tiff, (short)page), ImagingReason.NoSamples, (path, page)))
           from recorded in IO.lift(() => page is 0 && Recorded(tiff))
           let finished = IO.lift(() => Finished(tiff, bytes, path, (short)page))
           from image in recorded ? PictureFile.Camera(bytes, path, RasterFiles.Developed(bytes, path) | @catch(PictureFile.Unread, _ => finished)) : finished
           select image;

    [Description("Whether a camera recorded this and it is still to be developed: a DNG but one of finished light in floats, the old JPEG a CR2 opens with, or a color filter array")]
    private static bool Recorded(Tiff tiff)
        => (tiff.GetField(TiffTag.DNGVERSION) is not null && ((SampleFormat)tiff.Field(TiffTag.SAMPLEFORMAT) is not SampleFormat.IEEEFP || EncodingOf(tiff).IsNone))
            || (tiff.GetField(TiffTag.MAKE) is not null && (BitMiracle.LibTiff.Classic.Compression)tiff.Field(TiffTag.COMPRESSION) is OJPEG)
            || (Photometric)tiff.Field(TiffTag.PHOTOMETRIC) is (Photometric)TiffPhotometricInterpretation.ColorFilterArray;

    private static OpenedImage Finished(Tiff tiff, ImageBytes bytes, string path, short page) {
        FileMetadata metadata = Described(tiff, page);
        Seq<string> inks = Inks(tiff);
        OpenedImage image = OpenedImage.Of(metadata, Streamed, Some(Documents.Layers(bytes, path)).Filter(_ => page is 0));
        return image with {
            Layers = image.Layers.Map(layers => inks + layers),
            Pixels = reading => inks.Map(static (ink, index) => (Ink: ink, Index: index)).Find(row => Some(row.Ink) == reading.Layer).Match(
                Some: row => IO.lift(Pixels(tiff, path, reading, Some(row.Index)).Bind(plate => plate.ToFin(Fault.Of(ImagingReason.Unsupported, row.Ink)))),
                None: () => image.Pixels(reading)),
            Pages = IO.lift(() => (int)tiff.NumberOfDirectories()),
        };

        IO<PixelReader> Streamed(ImageReading reading)
            => IO.lift(Pixels(tiff, path, reading)).Bind(held => held.Match(Some: IO.pure, None: () => Converted(reading)))
                | @catch(static error => error.HasReason(ImagingReason.Unsupported) || error.HasReason(ImagingReason.Refused), _ => Converted(reading));

        IO<PixelReader> Converted(ImageReading reading)
            => RasterFiles.Image(bytes, path, Some(AlphaSample(tiff, tiff.Field(TiffTag.SAMPLESPERPIXEL)).IsSome ? AlphaConvention.Straight : AlphaConvention.Opaque), new Egami.Formats.Tiff.TiffReaderOptions { Page = page })
                .Bind(converted => converted.Pixels(reading));
    }

    private static bool Placed(Tiff tiff, short page)
        => tiff.SetDirectory(page) && (Whole(tiff)
            || toSeq(tiff.GetField(TiffTag.SUBIFD) is [_, { Value: long[] offsets }] ? offsets : []).Exists(offset => tiff.SetSubDirectory(offset) && Whole(tiff)) || tiff.SetDirectory(page));

    private static bool Whole(Tiff tiff) => (tiff.Field(TiffTag.SUBFILETYPE) & (int)FileType.REDUCEDIMAGE) is 0;

    private static FileMetadata Described(Tiff tiff, short page) {
        Option<double> density = Optional(tiff.GetField(TiffTag.XRESOLUTION)).Bind(resolution => FileMetadata.DotsPerInch(resolution[0].ToDouble(), tiff.Field(TiffTag.RESOLUTIONUNIT)));
        (Option<string> software, Seq<(string Key, string Value)> fields) = (Text(tiff, TiffTag.SOFTWARE), Text(tiff, TiffTag.IMAGEDESCRIPTION).ToSeq().Bind(FileMetadata.Fielded).Strict());
        (Option<string> Stamp, Option<TimeSpan> Offset) dated = (Text(tiff, TiffTag.DATETIME), Text(tiff, s_zone).Bind(FileMetadata.Zoned));
        Option<long> exif = tiff.GetField(TiffTag.EXIFIFD) is [var directory] ? Some(directory.ToLong()) : None;
        Option<long> opened = exif.Filter(tiff.ReadEXIFDirectory);
        Option<ushort> focal = opened.Bind(_ => Optional(tiff.GetField(TiffTag.EXIF_FOCALLENGTHIN35MMFILM))).Map(static field => field[0].ToUShort());
        Seq<(Option<string> Stamp, Option<TimeSpan> Offset)> original = opened.ToSeq()
            .Map(_ => (Text(tiff, TiffTag.EXIF_DATETIMEORIGINAL), Text(tiff, (TiffTag)(ushort)ExifTag.OffsetTimeOriginal).Bind(FileMetadata.Zoned))).Strict();
        exif.Iter(_ => ignore(Placed(tiff, page)));
        return FileMetadata.Of(software, original.Add(dated), density, fields) with { FocalLengthIn35mmFilm = focal };
    }

    private static Option<string> Text(Tiff tiff, TiffTag tag)
        => Optional(tiff.GetField(tag)).Map(static field => {
            ReadOnlySpan<byte> bytes = field[^1].GetBytes().AsSpan().TrimEnd((byte)0);
            return (Utf8.IsValid(bytes) ? Encoding.UTF8 : Encoding.Latin1).GetString(bytes);
        });

    private static Seq<string> Inks(Tiff tiff)
        => (Photometric)tiff.Field(TiffTag.PHOTOMETRIC) is Photometric.SEPARATED
            ? Text(tiff, TiffTag.INKNAMES).ToSeq().Bind(static names => toSeq(names.Split('\0', StringSplitOptions.RemoveEmptyEntries))) : [];

    internal static Option<(int Sample, AlphaConvention Convention)> AlphaSample(Tiff tiff, int samples)
        => tiff.GetField(TiffTag.EXTRASAMPLES) is [_, { Value: ExtraSample[] extras }] && extras.Length <= samples
            ? toSeq(extras).Map(static (kind, index) => (Kind: kind, Index: index))
                .Find(static held => held.Kind is ExtraSample.ASSOCALPHA or ExtraSample.UNASSALPHA)
                .Map(held => (samples - extras.Length + held.Index, held.Kind is ExtraSample.ASSOCALPHA ? AlphaConvention.Associated : AlphaConvention.Straight))
            : None;

    private static Fin<Option<PixelReader>> Pixels(Tiff tiff, string path, ImageReading reading, Option<int> plate = default)
        => from layout in TiffLayout.Of(tiff, path, reading.Values || plate.IsSome, plate)
           let format = (SampleFormat)tiff.Field(TiffTag.SAMPLEFORMAT)
           let bits = tiff.Field(TiffTag.BITSPERSAMPLE)
           from decode in Optional(Decoder(format, bits)).ToFin(Fault.Of(ImagingReason.Unsupported, (path, format, bits)))
           let content = reading.Values || plate.IsSome ? Some<PixelContent>(new PixelContent.Values())
               : EncodingOf(tiff).Map<PixelContent>(held => new PixelContent.Colors(layout.Alpha, Some(held)))
           select content.Map(held => PixelReader.Decoded(layout.Extent, held, path, reading.Partial, (region, canvas, token) => layout.Read(tiff, region, canvas, decode, token))
               .Turned(tiff.Field(TiffTag.ORIENTATION)));

    private static Action<ReadOnlySpan<byte>, Span<float>>? Decoder(SampleFormat format, int bits)
        => (format, bits) switch {
            (SampleFormat.UINT, 8) => static (row, samples) => Decoded<byte>(row, samples, byte.MaxValue),
            (SampleFormat.UINT, 16) => static (row, samples) => Decoded<ushort>(row, samples, ushort.MaxValue),
            (SampleFormat.UINT, 32) => static (row, samples) => Decoded<uint>(row, samples, uint.MaxValue),
            (SampleFormat.IEEEFP, 16) => static (row, samples) => Decoded<Half>(row, samples),
            (SampleFormat.IEEEFP, 32) => static (row, samples) => Decoded<float>(row, samples),
            (SampleFormat.IEEEFP, 64) => static (row, samples) => Decoded<double>(row, samples),
            _ => null,
        };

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

    private static void Decoded<T>(ReadOnlySpan<byte> bytes, Span<float> samples, float maximum = 1f) where T : unmanaged, INumberBase<T> {
        TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(bytes)[..samples.Length], samples);
        Span<float> integers = maximum is 1f ? [] : samples;
        TensorPrimitives.Divide(integers, maximum, integers);
    }

    // --- [WRITING]

    internal static IO<Unit> Written(PictureFile.Raster file, FileMetadata metadata, Stream stream)
        => file.Depth == OutputDepth.Bit
            ? Strips(stream, Seq(file.Pixels), file.Depth, 1, metadata, [(TiffTag.PHOTOMETRIC, [Photometric.MINISBLACK])])
            : IO.lift(RgbFields(file.Pixels.Content.Encoding, metadata)).Bind(fields => Strips(stream, Seq(file.Pixels), file.Depth, file.Alpha ? 4 : 3, metadata, fields));

    internal static IO<Unit> Written(PictureFile.Separations file, FileMetadata metadata, Stream stream) {
        string names = Latin1(string.Concat(file.Plates.Map(static plate => $"{plate.Ink}\0")));
        return from stated in IO.lift(file.Plates.Traverse(static plate => Fault.Unless(plate.Ink.Length > 0 && !plate.Ink.Contains('\0', StringComparison.Ordinal),
                   ImagingReason.Malformed, plate.Ink)).As())
               from canvas in IO.lift(PixelReader.Canvas(file.Plates.Map(static plate => plate.Coverage)))
               from written in Strips(stream, file.Plates.Map(static plate => plate.Coverage).Strict(), file.Depth, file.Plates.Count, metadata, [
                   (TiffTag.PHOTOMETRIC, [Photometric.SEPARATED]),
                   (TiffTag.INKSET, [file.Plates.Map(static plate => plate.Ink).AsEnumerable().SequenceEqual(s_process, StringComparer.OrdinalIgnoreCase) ? InkSet.CMYK : InkSet.MULTIINK]),
                   (TiffTag.NUMBEROFINKS, [file.Plates.Count]),
                   (TiffTag.INKNAMES, [names.Length, names]),
                   .. file.Profile.Map(static profile => (TiffTag.ICCPROFILE, new object[] { profile.Length, profile.ToArray() })).ToSeq(),
               ])
               select written;
    }

    internal static IO<Unit> Written(PictureFile.Dng file, FileMetadata metadata, Stream stream)
        => IO.lift((
                Fault.Unless(
                    file.Exposure.ForAll(static stops => float.Abs(stops) < int.MaxValue)
                        && file.FocalLength.ForAll(static focal => (double)focal.Millimeters is >= 0d and < int.MaxValue)
                        && file.Aperture.ForAll(static stop => stop is >= 0f and < int.MaxValue),
                    ImagingReason.Range, (file.Exposure, file.FocalLength, file.Aperture)),
                file.Pixels.Content.Encoding.Filter(static encoding => encoding.Transfer is Transfer.Linear).Map(static encoding => encoding.Gamut)
                    .ToFin(Fault.Of(ImagingReason.Unsupported, file.Pixels.Content)))
                .Apply(static (_, gamut) => gamut).As())
            .Bind(gamut => Strips(stream, Seq(file.Pixels), OutputDepth.Float32, 3, metadata, [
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
            ], NONE));

    private static Seq<(TiffTag Tag, object[] Values)> Stated<T>(TiffTag tag, Option<T> value) where T : notnull => value.Map(held => (tag, new object[] { held })).ToSeq();

    internal static Fin<Seq<(TiffTag Tag, object[] Values)>> RgbFields(Option<ColorEncoding> encoding, FileMetadata metadata)
        => encoding.Traverse(held => held.Icc(metadata.Created).ToFin(Fault.Of(ImagingReason.Unsupported, held))).As().Map(Seq<(TiffTag Tag, object[] Values)> (profile) =>
            [(TiffTag.PHOTOMETRIC, [Photometric.RGB]), .. profile.Map(static held => held.ToByteArray())
                .Map(static bytes => (TiffTag.ICCPROFILE, new object[] { bytes.Length, bytes })).ToSeq()]);

    private static string Latin1(string text) => Encoding.Latin1.GetString(Encoding.UTF8.GetBytes(text));

    internal static IO<Unit> Strips(
        Stream stream, Seq<PixelReader> pixels, OutputDepth depth, int channels, FileMetadata metadata,
        Seq<(TiffTag Tag, object[] Values)> fields, BitMiracle.LibTiff.Classic.Compression compression = ADOBE_DEFLATE, long beside = 0L) {
        PixelExtent extent = pixels[0].Extent;
        bool plates = pixels.Count > 1;
        int lanes = plates ? 1 : channels;
        BitMiracle.LibTiff.Classic.Compression stated = depth == OutputDepth.Bit ? CCITTFAX4 : compression;
        Seq<(TiffTag Tag, object[] Values)> directory = [
            (TiffTag.IMAGEWIDTH, [extent.Width]),
            (TiffTag.IMAGELENGTH, [extent.Height]),
            (TiffTag.BITSPERSAMPLE, [depth.Bits]),
            (TiffTag.SAMPLESPERPIXEL, [channels]),
            (TiffTag.SAMPLEFORMAT, [depth.Levels.IsSome ? SampleFormat.UINT : SampleFormat.IEEEFP]),
            (TiffTag.PLANARCONFIG, [plates ? PlanarConfig.SEPARATE : PlanarConfig.CONTIG]),
            (TiffTag.ORIENTATION, [Orientation.TOPLEFT]),
            .. channels is 4 && !plates ? Seq((TiffTag.EXTRASAMPLES, new object[] { 1, new[] { (short)ExtraSample.UNASSALPHA } })) : [],
            .. Stated(TiffTag.SOFTWARE, metadata.Software),
            .. Stated(TiffTag.DATETIME, metadata.Stamp),
            .. Stated(s_zone, metadata.Zone),
            .. Stated(TiffTag.XRESOLUTION, metadata.Density.Map(static density => (float)density)),
            .. Stated(TiffTag.YRESOLUTION, metadata.Density.Map(static density => (float)density)),
            .. Stated(TiffTag.RESOLUTIONUNIT, metadata.Density.Map(static _ => ResUnit.INCH)),
            (TiffTag.COMPRESSION, [stated]),
            .. stated is ADOBE_DEFLATE ? Seq((TiffTag.PREDICTOR, new object[] { depth.Predictor })) : [],
            .. fields,
        ];
        long line = ((long)extent.Width * lanes * depth.Bits + 7) / 8;
        long stored = line * extent.Height * pixels.Count * 65 / 64
            + fields.AsEnumerable().SelectMany(static field => field.Values).OfType<byte[]>().Sum(static long (byte[] bytes) => bytes.Length) + beside + (1L << 20);
        return (from description in IO.lift(metadata.Description)
                from tiff in Opened(stream, nameof(Tiff), stored > uint.MaxValue ? "w8" : "w")
                from described in IO.lift((directory + Stated(TiffTag.IMAGEDESCRIPTION, description.Map(Latin1)))
                    .TraverseM(field => Fault.Unless(tiff.SetField(field.Tag, field.Values), ImagingReason.Refused, field.Tag)).As())
                from sized in IO.lift(Fault.Unless(line == tiff.ScanlineSize(), ImagingReason.Oversize, (extent, depth, channels)))
                let rows = (int)long.Clamp((1 << 18) / line, 1, extent.Height)
                let strips = (int)(((long)extent.Height + rows - 1) / rows)
                from stripped in IO.lift(Fault.Unless(tiff.SetField(TiffTag.ROWSPERSTRIP, rows), ImagingReason.Refused, TiffTag.ROWSPERSTRIP))
                from written in PixelReader.Strips(pixels, rows,
                    (_, strip, frame, destination) => {
                        using Stream coded = stated is ADOBE_DEFLATE ? new ZLibStream(destination.AsStream(), CompressionLevel.Optimal) : destination.AsStream();
                        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(checked(extent.Width * lanes));
                        using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate((int)line);
                        using MemoryOwner<byte> scratch = MemoryOwner<byte>.Allocate(stated is ADOBE_DEFLATE ? (int)line : 0);
                        Range(strip * rows, int.Min(rows, extent.Height - strip * rows)).Iter(y => {
                            Sampled(frame, y, lanes, samples.Span);
                            depth.Encode(samples.Span, encoded.Span);
                            coded.Write((stated is ADOBE_DEFLATE ? depth.Predicted(encoded.Memory, lanes, scratch.Memory) : encoded.Memory).Span);
                        });
                    },
                    (plane, strip, coded, _) => {
                        ArraySegment<byte> bytes = coded.DangerousGetArray();
                        int index = plane * strips + strip;
                        return ValueTask.FromResult(Fault.Unless((stated is CCITTFAX4
                            ? tiff.WriteEncodedStrip(index, bytes.Array, bytes.Offset, bytes.Count)
                            : tiff.WriteRawStrip(index, bytes.Array, bytes.Offset, bytes.Count)) >= 0, ImagingReason.Refused, nameof(Tiff), index));
                    })
                from flushed in IO.lift(() => Fault.Unless(tiff.Flush(), ImagingReason.Refused, extent))
                select flushed).Bracket();
    }

    private static void Sampled(PixelFrame frame, int y, int lanes, Span<float> samples) {
        if (lanes >= 3) {
            frame.Samples(y, samples);
            return;
        }

        using MemoryOwner<float> colors = MemoryOwner<float>.Allocate(3 * samples.Length);
        frame.Samples(y, colors.Span);
        ReadOnlySpan<Vector3> pixels = MemoryMarshal.Cast<float, Vector3>(colors.Span);
        Vector3 weights = frame.Content is PixelContent.Colors colored ? colored.Stated.IfNone(ColorEncoding.Srgb).Gamut.Luminance : Vector3.UnitX;
        for (int x = 0; x < samples.Length; x++) samples[x] = Vector3.Dot(pixels[x], weights);
    }
}
