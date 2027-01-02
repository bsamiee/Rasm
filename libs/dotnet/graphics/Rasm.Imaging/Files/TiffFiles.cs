using System.Collections.Generic;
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
using SixLabors.ImageSharp.Formats.Tiff.Constants;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using Wacton.Unicolour;
using static BitMiracle.LibTiff.Classic.Compression;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed record TiffLayout(PixelExtent Extent, Size Cell, int Bytes, int Stride, int Interleaved, ILookup<short, (int Sample, int Component)> Planes, AlphaConvention Alpha) {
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
            let lanes = Seq(0, 1, 2).Map(component => (Sample: first + component % colors, Component: component)) + fourth.Map(static sample => (Sample: sample, Component: 3)).ToSeq()
            let strideSamples = separate ? 1 : samples
            select new TiffLayout(extent, cell, bytes, stride, strideSamples, lanes.AsEnumerable().ToLookup(lane => (short)(lane.Sample / strideSamples)),
                alpha.Map(static held => held.Convention).IfNone(AlphaConvention.Opaque));
    }

    internal IEnumerable<PixelDamage> Read(Tiff tiff, Rectangle region, Memory2D<Vector4> canvas, Action<ReadOnlySpan<byte>, Span<float>> decode, Vector3 gain, CancellationToken token) {
        using MemoryOwner<byte> bytes = MemoryOwner<byte>.Allocate(Bytes);
        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(checked(Cell.Width * Interleaved));
        canvas.Span.Fill(Vector4.UnitW);
        foreach (PixelDamage damage in (
                from lanes in Planes
                from top in Enumerable.Sequence(region.Top / Cell.Height * Cell.Height, region.Bottom - 1, Cell.Height)
                from left in Enumerable.Sequence(region.Left / Cell.Width * Cell.Width, region.Right - 1, Cell.Width)
                select Block(lanes, top, left)).SelectMany(static found => found.AsEnumerable()))
            yield return damage;

        if (gain != Vector3.One) {
            Vector4 balance = new(gain, 1f);
            for (int y = 0; y < canvas.Height; y++)
                foreach (ref Vector4 pixel in canvas.Span.GetRowSpan(y)) pixel *= balance;
        }

        Option<PixelDamage> Block(IGrouping<short, (int Sample, int Component)> lanes, int top, int left) {
            token.ThrowIfCancellationRequested();
            Rectangle held = Rectangle.Intersect(region, Rectangle.FromLTRB(left, top, int.Min(left + Cell.Width, Extent.Width), int.Min(top + Cell.Height, Extent.Height)));
            ArraySegment<byte> buffer = bytes.DangerousGetArray();
            int read;
            lock (tiff) {
                read = tiff.IsTiled()
                    ? tiff.ReadEncodedTile(tiff.ComputeTile(left, top, 0, lanes.Key), buffer.Array, buffer.Offset, buffer.Count)
                    : tiff.ReadEncodedStrip(tiff.ComputeStrip(top, lanes.Key), buffer.Array, buffer.Offset, buffer.Count);
            }

            Span2D<Vector4> target = canvas.Span.Slice(held.Top - region.Top, held.Left - region.Left, held.Height, held.Width);
            if (read < (long)Stride * (held.Bottom - top)) {
                target.Clear();
                return new PixelDamage(held, Fault.Of(ImagingReason.Damaged, (lanes.Key, top, left, read)));
            }

            Span2D<float> source = samples.Span.Slice((held.Left - left) * Interleaved, held.Width * Interleaved).AsSpan2D(held.Width, Interleaved);
            for (int row = 0; row < held.Height; row++) {
                decode(bytes.Span.Slice((held.Top - top + row) * Stride, Stride), samples.Span);
                Span2D<float> output = MemoryMarshal.Cast<Vector4, float>(target.GetRowSpan(row)).AsSpan2D(held.Width, 4);
                foreach ((int sample, int component) in lanes)
                    source.GetColumn(sample % Interleaved).CopyTo(output.GetColumn(component));
            }

            return None;
        }
    }
}

file sealed class BorrowedTiffStream(bool layered) : TiffStream {
    public bool Layered { get; } = layered;

    public override void Close(object clientData) { }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TiffFiles {
    private static readonly Seq<(short Code, WhitePoint White)> s_calibrations = Seq<(short Code, Illuminant Light)>(
        (21, Illuminant.D65), (17, Illuminant.A), (19, Illuminant.C), (20, Illuminant.D55), (22, Illuminant.D75), (23, Illuminant.D50))
        .Map(static lamp => (lamp.Code, lamp.Light.GetWhitePoint(Observer.Degree2))).Strict();

    private static readonly TiffTag s_zone = (TiffTag)(ushort)ExifTag.OffsetTime;
    private static readonly float[] s_neutral = [1f, 1f, 1f];

    private static readonly TiffFieldInfo[] s_fields = [
        new(s_zone, TiffFieldInfo.Variable, TiffFieldInfo.Variable, TiffType.ASCII, FieldBit.Custom, okToChange: true, passCount: false, nameof(ExifTag.OffsetTime)),
        new(TiffTag.EXIF_FNUMBER, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, nameof(ExifTag.FNumber)),
        new(TiffTag.EXIF_FOCALLENGTH, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, nameof(ExifTag.FocalLength)),
        new(TiffTag.EXIF_FOCALLENGTHIN35MMFILM, 1, 1, TiffType.SHORT, FieldBit.Custom, okToChange: true, passCount: false, nameof(ExifTag.FocalLengthIn35mmFilm)),
    ];

    private static readonly TiffFieldInfo s_unread = new(Documents.SourceField.Tag, TiffFieldInfo.Variable2, TiffFieldInfo.Variable2, TiffType.UNDEFINED,
        FieldBit.Ignore, okToChange: true, passCount: true, nameof(ExifTag.ImageSourceData));

    private static readonly Tiff.TiffExtendProc? s_previous = Tiff.SetTagExtender(Extend);
    private static readonly TiffStream s_layered = new BorrowedTiffStream(layered: true);
    private static readonly TiffStream s_flat = new BorrowedTiffStream(layered: false);
    private static readonly ImmutableArray<string> s_process = ["Cyan", "Magenta", "Yellow", "Black"];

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

    internal static IO<OpenedImage> Image(ImageBytes bytes, string path, int page, bool applyOrientation)
        => from stream in use(bytes.Open)
           from tiff in Opened(stream, path, "r", layered: false)
           from placed in IO.lift(() => Fault.Unless(page is >= 0 and <= short.MaxValue && Placed(tiff, (short)page), ImagingReason.NoSamples, (path, page)))
           from recorded in IO.lift(() => page is 0 && Recorded(tiff))
           let finished = IO.lift(() => Finished(tiff, bytes, path, (short)page, applyOrientation))
           from image in recorded ? PictureFile.Camera(bytes, path,
               RasterFiles.Developed(bytes, path, orient: applyOrientation) | @catch(PictureFile.Unread, _ => finished), orient: applyOrientation) : finished
           select image;

    private static bool Recorded(Tiff tiff)
        => (tiff.GetField(TiffTag.DNGVERSION) is not null && ((SampleFormat)tiff.Field(TiffTag.SAMPLEFORMAT) is not SampleFormat.IEEEFP || EncodingOf(tiff).IsNone))
            || (tiff.GetField(TiffTag.MAKE) is not null && (BitMiracle.LibTiff.Classic.Compression)tiff.Field(TiffTag.COMPRESSION) is OJPEG)
            || (Photometric)tiff.Field(TiffTag.PHOTOMETRIC) is (Photometric)TiffPhotometricInterpretation.ColorFilterArray;

    private static OpenedImage Finished(Tiff tiff, ImageBytes bytes, string path, short page, bool applyOrientation) {
        int orientation = applyOrientation ? tiff.Field(TiffTag.ORIENTATION) : (int)Orientation.TOPLEFT;
        FileMetadata metadata = Described(tiff, page);
        Seq<string> inks = (Photometric)tiff.Field(TiffTag.PHOTOMETRIC) is Photometric.SEPARATED
            ? Text(tiff, TiffTag.INKNAMES).ToSeq().Bind(static names => toSeq(names.Split('\0', StringSplitOptions.RemoveEmptyEntries))) : [];
        OpenedImage image = OpenedImage.Of(metadata, Streamed, Some(Documents.Layers(bytes, path, page)));
        return image with {
            Layers = image.Layers.Map(layers => inks + layers),
            Pixels = reading => inks.Map(static (ink, index) => (Ink: ink, Index: index)).Find(row => Some(row.Ink) == reading.Layer).Match(
                Some: row => IO.lift(() => Read(() => Pixels(tiff, path, reading, orientation, Some(row.Index)))),
                None: () => image.Pixels(reading)),
            Pages = IO.lift(() => (int)Read(tiff.NumberOfDirectories)),
        };

        IO<PixelReader> Streamed(ImageReading reading)
            => IO.lift(() => Read(() => Pixels(tiff, path, reading, orientation)))
                | @catch(static error => error.HasReason(ImagingReason.Unsupported) || error.HasReason(ImagingReason.Refused),
                    _ => RasterFiles.Image(bytes, path, Some(Read(() => AlphaSample(tiff, tiff.Field(TiffTag.SAMPLESPERPIXEL))).IsSome ? AlphaConvention.Straight : AlphaConvention.Opaque),
                        new Egami.Formats.Tiff.TiffReaderOptions { Page = page }, orient: applyOrientation).Bind(converted => converted.Pixels(reading)));

        T Read<T>(Func<T> read) {
            lock (tiff) return read();
        }
    }

    internal static bool Placed(Tiff tiff, short page)
        => tiff.SetDirectory(page) && (Whole(tiff)
            || toSeq(tiff.GetField(TiffTag.SUBIFD) is [_, { Value: long[] offsets }] ? offsets : []).Exists(offset => tiff.SetSubDirectory(offset) && Whole(tiff)) || tiff.SetDirectory(page));

    private static bool Whole(Tiff tiff) => (tiff.Field(TiffTag.SUBFILETYPE) & (int)FileType.REDUCEDIMAGE) is 0;

    private static FileMetadata Described(Tiff tiff, short page) {
        (Option<double> density, Option<double> vertical) = (Resolution(TiffTag.XRESOLUTION), Resolution(TiffTag.YRESOLUTION));
        Option<float> exposure = Value(TiffTag.BASELINEEXPOSURE).Map(static value => value.ToFloat());
        (Option<string> software, Seq<(string Key, string Value)> fields) = (Text(tiff, TiffTag.SOFTWARE), Text(tiff, TiffTag.IMAGEDESCRIPTION).ToSeq().Bind(FileMetadata.Fielded).Strict());
        (Option<string> Stamp, Option<TimeSpan> Offset) dated = (Text(tiff, TiffTag.DATETIME), Text(tiff, s_zone).Bind(FileMetadata.Zoned));
        Option<long> exif = tiff.GetField(TiffTag.EXIFIFD) is [var directory] ? Some(directory.ToLong()) : None;
        Option<long> opened = exif.Filter(tiff.ReadEXIFDirectory);
        Option<FieldValue> focal = opened.Bind(_ => Value(TiffTag.EXIF_FOCALLENGTHIN35MMFILM));
        Option<FieldValue> lens = opened.Bind(_ => Value(TiffTag.EXIF_FOCALLENGTH));
        Option<FieldValue> aperture = opened.Bind(_ => Value(TiffTag.EXIF_FNUMBER));
        Seq<(Option<string> Stamp, Option<TimeSpan> Offset)> original = opened.ToSeq()
            .Map(_ => (Text(tiff, TiffTag.EXIF_DATETIMEORIGINAL), Text(tiff, (TiffTag)(ushort)ExifTag.OffsetTimeOriginal).Bind(FileMetadata.Zoned))).Strict();
        exif.Iter(_ => ignore(Placed(tiff, page)));
        return FileMetadata.Of(software, original.Add(dated), density, fields) with {
            VerticalDensity = vertical,
            BaselineExposure = exposure,
            FocalLengthIn35mmFilm = (focal || Value(TiffTag.EXIF_FOCALLENGTHIN35MMFILM)).Map(static value => value.ToUShort()),
            LensFocalLength = (lens || Value(TiffTag.EXIF_FOCALLENGTH)).Map(static value => UnitsNet.Length.FromMillimeters(value.ToDouble())),
            Aperture = (aperture || Value(TiffTag.EXIF_FNUMBER)).Map(static value => value.ToFloat()),
        };

        Option<FieldValue> Value(TiffTag tag) => tiff.GetField(tag) is [var held] ? Some(held) : None;
        Option<double> Resolution(TiffTag tag) => Value(tag).Bind(value => FileMetadata.DotsPerInch(value.ToDouble(), tiff.Field(TiffTag.RESOLUTIONUNIT)));
    }

    private static Option<string> Text(Tiff tiff, TiffTag tag)
        => Optional(tiff.GetField(tag)).Map(static field => {
            ReadOnlySpan<byte> bytes = field[^1].GetBytes().AsSpan().TrimEnd((byte)0);
            return (Utf8.IsValid(bytes) ? Encoding.UTF8 : Encoding.Latin1).GetString(bytes);
        });

    internal static Option<(int Sample, AlphaConvention Convention)> AlphaSample(Tiff tiff, int samples)
        => tiff.GetField(TiffTag.EXTRASAMPLES) is [_, { Value: ExtraSample[] extras }] && extras.Length <= samples
            ? toSeq(extras).Map(static (kind, index) => (Kind: kind, Index: index))
                .Find(static held => held.Kind is ExtraSample.ASSOCALPHA or ExtraSample.UNASSALPHA)
                .Map(held => (samples - extras.Length + held.Index, held.Kind is ExtraSample.ASSOCALPHA ? AlphaConvention.Associated : AlphaConvention.Straight))
            : None;

    private static Fin<PixelReader> Pixels(Tiff tiff, string path, ImageReading reading, int orientation, Option<int> plate = default)
        => from layout in TiffLayout.Of(tiff, path, reading.Values && plate.IsNone, plate)
           let format = (SampleFormat)tiff.Field(TiffTag.SAMPLEFORMAT)
           let bits = tiff.Field(TiffTag.BITSPERSAMPLE)
           from decode in Optional(Decoder(format, bits)).ToFin(Fault.Of(ImagingReason.Unsupported, (path, format, bits)))
           let profile = reading.Values || plate.IsSome ? Some<(PixelContent Content, Vector3 Gain)>((new PixelContent.Values(), Vector3.One))
               : Profile(tiff).Map<(PixelContent Content, Vector3 Gain)>(held => (new PixelContent.Colors(layout.Alpha, Some(held.Encoding)), held.Gain))
           from held in profile.ToFin(Fault.Of(ImagingReason.Unsupported, path))
           select PixelReader.Decoded(layout.Extent, held.Content, path, reading.Partial, (region, canvas, token) => layout.Read(tiff, region, canvas, decode, held.Gain, token))
               .Turned(orientation);

    private static Action<ReadOnlySpan<byte>, Span<float>>? Decoder(SampleFormat format, int bits)
        => (format, bits) switch {
            (SampleFormat.UINT, 8) => Decoded<byte>,
            (SampleFormat.UINT, 16) => Decoded<ushort>,
            (SampleFormat.UINT, 32) => Decoded<uint>,
            (SampleFormat.IEEEFP, 16) => Converted<Half>,
            (SampleFormat.IEEEFP, 32) => Converted<float>,
            (SampleFormat.IEEEFP, 64) => Converted<double>,
            _ => null,
        };

    internal static Option<ColorEncoding> EncodingOf(Tiff tiff) => Profile(tiff).Map(static profile => profile.Encoding);

    private static Option<(ColorEncoding Encoding, Vector3 Gain)> Profile(Tiff tiff)
        => (tiff.GetField(TiffTag.ICCPROFILE), (Photometric)tiff.Field(TiffTag.PHOTOMETRIC)) switch {
            ([_, var bytes], _) => ColorEncoding.Of(new IccProfile(bytes.GetBytes())).Map(static encoding => (encoding, Vector3.One)),
            (_, (Photometric)TiffPhotometricInterpretation.LinearRaw) => Calibrated(tiff),
            _ => Some(((SampleFormat)tiff.Field(TiffTag.SAMPLEFORMAT) is SampleFormat.IEEEFP ? ColorEncoding.LinearSrgb : ColorEncoding.Srgb, Vector3.One)),
        };

    private static Option<(ColorEncoding Encoding, Vector3 Gain)> Calibrated(Tiff tiff) {
        if (tiff.GetField(TiffTag.COLORMATRIX2) is not null || Values(TiffTag.COLORMATRIX1) is not { Length: 9 } rows) return None;
        Matrix4x4 correction = Values(TiffTag.CAMERACALIBRATION1) is { Length: 9 } camera ? Gamut.Homogeneous(camera, 3) : Matrix4x4.Identity;
        Vector3 analog = Values(TiffTag.ANALOGBALANCE) is { Length: 3 } gains ? new Vector3(gains) : Vector3.One;
        Matrix4x4 fromXyz = Gamut.Homogeneous(rows, 3) * correction * Matrix4x4.CreateScale(analog);
        Option<Vector3> neutral = Values(TiffTag.ASSHOTNEUTRAL) switch {
            [var r, var g, var b] => Some(new Vector3(r, g, b)),
            _ when Values(TiffTag.ASSHOTWHITEXY) is [var x, var y] => Some(Vector3.Transform(Gamut.Vector(new WhitePoint(x, y)), fromXyz)),
            _ when tiff.GetField(TiffTag.CALIBRATIONILLUMINANT1) is [var light] => s_calibrations.Find(lamp => lamp.Code == light.ToShort())
                .Map(lamp => Vector3.Transform(Gamut.Vector(lamp.White), fromXyz)),
            _ => None,
        };
        return from toXyz in ColorTransform.Affine.Inverted(fromXyz).ToOption()
               from white in neutral.Filter(static value => Vector3.GreaterThanAll(value, Vector3.Zero))
               from gamut in Gamut.Of(toXyz, Vector3.Transform(white, toXyz)).ToOption()
               select (ColorEncoding.Linear(gamut), Vector3.One / white);

        float[]? Values(TiffTag tag) => tiff.GetField(tag)?[^1].ToFloatArray();
    }

    private static void Converted<T>(ReadOnlySpan<byte> bytes, Span<float> samples) where T : unmanaged, INumberBase<T>
        => TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(bytes)[..samples.Length], samples);

    internal static void Decoded<T>(ReadOnlySpan<byte> bytes, Span<float> samples) where T : unmanaged, IBinaryInteger<T>, IMinMaxValue<T> {
        Converted<T>(bytes, samples);
        TensorPrimitives.Divide(samples, float.CreateChecked(T.MaxValue), samples);
    }

    // --- [WRITING]

    internal static IO<Unit> Written(PictureFile.Raster file, FileMetadata metadata, Stream stream) {
        bool gray = file.Grayscale || file.Depth == OutputDepth.Bit;
        int channels = (gray ? 1 : 3) + (file.Alpha && file.Depth != OutputDepth.Bit ? 1 : 0);
        return IO.lift(gray ? Fin.Succ<Seq<(TiffTag, object[])>>([(TiffTag.PHOTOMETRIC, [Photometric.MINISBLACK])]) : RgbFields(file.Pixels.Content.Encoding, metadata))
            .Bind(fields => Strips(stream, Seq(file.Pixels), file.Depth, channels, metadata, fields, file.TiffCompression));
    }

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

    internal static IO<Unit> Written(PictureFile.Dng file, FileMetadata metadata, Stream stream) {
        FileMetadata optics = metadata with {
            BaselineExposure = file.Exposure | metadata.BaselineExposure,
            LensFocalLength = file.FocalLength | metadata.LensFocalLength,
            Aperture = file.Aperture | metadata.Aperture,
        };
        return from stated in IO.lift(Fault.Unless(
                   optics.BaselineExposure.ForAll(static stops => float.Abs(stops) < int.MaxValue)
                       && optics.LensFocalLength.ForAll(static focal => (double)focal.Millimeters is >= 0d and < int.MaxValue)
                       && optics.Aperture.ForAll(static stop => stop is >= 0f and < int.MaxValue),
                   ImagingReason.Range, (optics.BaselineExposure, optics.LensFocalLength, optics.Aperture)))
               from gamut in IO.lift(file.Pixels.Content.Encoding.Filter(static encoding => encoding.Transfer is Transfer.Linear).Map(static encoding => encoding.Gamut)
                   .ToFin(Fault.Of(ImagingReason.Unsupported, file.Pixels.Content)))
               let lamp = s_calibrations.Find(light => light.White == gamut.Configuration.Rgb.WhitePoint).IfNone(s_calibrations[0])
               let basis = new Configuration(gamut.Configuration.Rgb, new XyzConfiguration(lamp.White))
               let matrix = Gamut.Columns(basis, ColourSpace.Xyz, basis, ColourSpace.RgbLinear)
               from written in Strips(stream, Seq(file.Pixels), ImageFormat.Dng.Depths[0], 3, optics, [
                   (TiffTag.SUBFILETYPE, [0]),
                (TiffTag.PHOTOMETRIC, [(Photometric)TiffPhotometricInterpretation.LinearRaw]),
                (TiffTag.UNIQUECAMERAMODEL, [file.CameraModel]),
                .. Seq(TiffTag.DNGVERSION, TiffTag.DNGBACKWARDVERSION).Map(static tag => (tag, new object[] { new byte[] { 1, 4, 0, 0 } })),
                (TiffTag.COLORMATRIX1, [9, Enumerable.Range(0, 9).Select(at => matrix[at % 3, at / 3]).ToArray()]),
                (TiffTag.CALIBRATIONILLUMINANT1, [lamp.Code]),
                (TiffTag.ASSHOTNEUTRAL, [3, s_neutral]),
            ], NONE)
               select written;
    }

    private static Seq<(TiffTag Tag, object[] Values)> Stated<T>(TiffTag tag, Option<T> value) where T : notnull => value.Map(held => (tag, new object[] { held })).ToSeq();

    internal static Fin<Seq<(TiffTag Tag, object[] Values)>> RgbFields(Option<ColorEncoding> encoding, FileMetadata metadata)
        => encoding.Traverse(held => held.Icc(metadata.Created).ToFin(Fault.Of(ImagingReason.Unsupported, held))).As().Map(Seq<(TiffTag Tag, object[] Values)> (profile) =>
            [(TiffTag.PHOTOMETRIC, [Photometric.RGB]), .. profile.Map(static held => held.ToByteArray())
                .Map(static bytes => (TiffTag.ICCPROFILE, new object[] { bytes.Length, bytes })).ToSeq()]);

    private static string Latin1(string text) => Encoding.Latin1.GetString(Encoding.UTF8.GetBytes(text));

    internal static IO<Unit> Strips(
        Stream stream, Seq<PixelReader> pixels, OutputDepth depth, int channels, FileMetadata metadata,
        Seq<(TiffTag Tag, object[] Values)> fields, Option<BitMiracle.LibTiff.Classic.Compression> compression = default, long beside = 0L) {
        PixelExtent extent = pixels[0].Extent;
        bool plates = pixels.Count > 1;
        int lanes = plates ? 1 : channels;
        BitMiracle.LibTiff.Classic.Compression stated = compression.IfNone(depth == OutputDepth.Bit ? CCITTFAX4 : ADOBE_DEFLATE);
        bool deflate = stated is ADOBE_DEFLATE && depth != OutputDepth.Bit;
        AlphaConvention alpha = pixels[0].Content is PixelContent.Colors { Alpha: var held } && held == AlphaConvention.Associated ? held : AlphaConvention.Straight;
        ExtraSample extra = alpha == AlphaConvention.Associated ? ExtraSample.ASSOCALPHA : ExtraSample.UNASSALPHA;
        Seq<(TiffTag Tag, object[] Values)> directory = [
            (TiffTag.IMAGEWIDTH, [extent.Width]),
            (TiffTag.IMAGELENGTH, [extent.Height]),
            (TiffTag.BITSPERSAMPLE, [depth.Bits]),
            (TiffTag.SAMPLESPERPIXEL, [channels]),
            (TiffTag.SAMPLEFORMAT, [depth.Levels.IsSome ? SampleFormat.UINT : SampleFormat.IEEEFP]),
            (TiffTag.PLANARCONFIG, [plates ? PlanarConfig.SEPARATE : PlanarConfig.CONTIG]),
            (TiffTag.ORIENTATION, [Orientation.TOPLEFT]),
            .. lanes is 2 or 4 ? Seq((TiffTag.EXTRASAMPLES, new object[] { 1, new[] { (short)extra } })) : [],
            .. Stated(TiffTag.SOFTWARE, metadata.Software),
            .. Stated(TiffTag.DATETIME, metadata.Stamp),
            .. Stated(s_zone, metadata.Zone),
            .. Stated(TiffTag.XRESOLUTION, metadata.Density.Map(static density => (float)density)),
            .. Stated(TiffTag.YRESOLUTION, metadata.VerticalDensity.Map(static density => (float)density)),
            .. Stated(TiffTag.RESOLUTIONUNIT, metadata.VerticalDensity.Map(static _ => ResUnit.INCH)),
            .. Stated(TiffTag.EXIF_FOCALLENGTHIN35MMFILM, metadata.FocalLengthIn35mmFilm),
            .. Stated(TiffTag.EXIF_FOCALLENGTH, metadata.LensFocalLength.Map(static focal => (float)focal.Millimeters)),
            .. Stated(TiffTag.EXIF_FNUMBER, metadata.Aperture),
            .. Stated(TiffTag.BASELINEEXPOSURE, metadata.BaselineExposure),
            (TiffTag.COMPRESSION, [stated]),
            .. deflate ? Seq((TiffTag.PREDICTOR, new object[] { depth.Predictor })) : [],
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
                        using Stream coded = deflate ? new ZLibStream(destination.AsStream(), CompressionLevel.Optimal) : destination.AsStream();
                        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(checked(extent.Width * lanes));
                        using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate((int)line);
                        using MemoryOwner<byte> scratch = MemoryOwner<byte>.Allocate(deflate ? (int)line : 0);
                        Range(strip * rows, int.Min(rows, extent.Height - strip * rows)).Iter(y => {
                            frame.Samples(y, samples.Span, alpha);
                            depth.Encode(samples.Span, encoded.Span);
                            coded.Write((deflate ? depth.Predicted(encoded.Memory, lanes, scratch.Memory) : encoded.Memory).Span);
                        });
                    },
                    (plane, strip, coded, _) => {
                        ArraySegment<byte> bytes = coded.DangerousGetArray();
                        int index = plane * strips + strip;
                        return ValueTask.FromResult(Fault.Unless((deflate || stated is NONE
                            ? tiff.WriteRawStrip(index, bytes.Array, bytes.Offset, bytes.Count)
                            : tiff.WriteEncodedStrip(index, bytes.Array, bytes.Offset, bytes.Count)) >= 0, ImagingReason.Refused, nameof(Tiff), index));
                    })
                from flushed in IO.lift(() => Fault.Unless(tiff.Flush(), ImagingReason.Refused, extent))
                select flushed).Bracket();
    }
}
