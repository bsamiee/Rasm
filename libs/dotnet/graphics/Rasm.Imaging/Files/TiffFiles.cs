using System.Drawing;
using System.IO.Compression;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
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

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record TiffLayout(int Width, int Height, Size Cell, int Bytes, int Interleaved, int Planes, Seq<(int Sample, int Component)> Lanes, bool Associated) {
    public static Fin<TiffLayout> Of(Tiff tiff, string path) {
        int Field(TiffTag tag) => tiff.GetFieldDefaulted(tag)[0].ToInt();
        (int width, int height, int samples, Photometric photometric) = (Field(TiffTag.IMAGEWIDTH), Field(TiffTag.IMAGELENGTH), Field(TiffTag.SAMPLESPERPIXEL), (Photometric)Field(TiffTag.PHOTOMETRIC));
        int interleaved = (PlanarConfig)Field(TiffTag.PLANARCONFIG) is PlanarConfig.SEPARATE ? 1 : samples;
        (Size cell, int bytes) = tiff.IsTiled()
            ? (new Size(Field(TiffTag.TILEWIDTH), Field(TiffTag.TILELENGTH)), tiff.TileSize())
            : (new Size(width, tiff.StripSize() / int.Max(tiff.ScanlineSize(), 1)), tiff.StripSize());
        return
            from sized in Fault.Unless(width > 0 && height > 0 && cell is { Width: > 0, Height: > 0 } && bytes > 0, ImagingReason.Refused, path)
            from colors in (photometric, samples) switch {
                (Photometric.RGB, >= 3) => Fin.Succ(3),
                (Photometric.MINISBLACK, >= 1) => 1,
                _ => Fault.Of(ImagingReason.Unsupported, (path, photometric, samples)),
            }
            let alpha = (tiff.GetField(TiffTag.EXTRASAMPLES) is [_, { Value: ExtraSample[] extras }] ? toSeq(extras) : [])
                .Map((kind, index) => (Kind: kind, Sample: colors + index))
                .Find(held => held.Sample < samples && held.Kind is ExtraSample.ASSOCALPHA or ExtraSample.UNASSALPHA)
            select new TiffLayout(
                width, height, cell, bytes, interleaved, samples / interleaved,
                Seq(0, 1, 2).Map(component => (Sample: component % colors, Component: component)) + alpha.Map(static held => (held.Sample, Component: 3)).ToSeq(),
                alpha.Exists(static held => held.Kind is ExtraSample.ASSOCALPHA));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class BorrowedTiffStream : TiffStream {
    public override void Close(object clientData) { }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TiffFiles {

    // --- [CASES]

    private const TiffTag OffsetTime = (TiffTag)36880;
    private static readonly float[] s_neutral = [1f, 1f, 1f];
    private static readonly TiffFieldInfo s_zone = new(OffsetTime, TiffFieldInfo.Variable, TiffFieldInfo.Variable, TiffType.ASCII, FieldBit.Custom, okToChange: true, passCount: false, nameof(OffsetTime));
    private static readonly Seq<TiffFieldInfo> s_optics = [
        new(TiffTag.EXIF_FNUMBER, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, "FNumber"),
        new(TiffTag.EXIF_FOCALLENGTH, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, "FocalLength"),
    ];

    public static IO<Unit> Written(ImageFile.Tiff file, FileMetadata metadata, Stream stream)
        => IO.lift(RgbFields(file.Frame.Content.Encoding, metadata))
            .Bind(fields => Strips(stream, file.Frame, file.Depth, file.Alpha ? 4 : 3, Compression.ADOBE_DEFLATE, metadata, fields, []));

    public static IO<Unit> Written(ImageFile.Dng file, FileMetadata metadata, Stream stream)
        => IO.lift((
                Fault.Unless(
                    file.Exposure.ForAll(static stops => float.Abs(stops) < int.MaxValue) && file.FocalLength.ForAll(static focal => (double)focal.Millimeters is >= 0d and < int.MaxValue) && file.Aperture.ForAll(static stop => stop is >= 0f and < int.MaxValue),
                    ImagingReason.Range, (file.Exposure, file.FocalLength, file.Aperture)),
                file.Frame.Content.Encoding.Filter(static encoding => encoding.Transfer is Transfer.Linear).Map(static encoding => encoding.Gamut).ToFin(Fault.Of(ImagingReason.Unsupported, file.Frame.Content)))
                .Apply(static (_, gamut) => gamut).As())
            .Bind(gamut => Strips(stream, file.Frame, OutputDepth.Float32, 3, Compression.NONE, metadata, [
                (TiffTag.SUBFILETYPE, [0]),
                (TiffTag.PHOTOMETRIC, [(Photometric)TiffPhotometricInterpretation.LinearRaw]),
                (TiffTag.UNIQUECAMERAMODEL, [file.CameraModel]),
                .. Seq(TiffTag.DNGVERSION, TiffTag.DNGBACKWARDVERSION).Map(static tag => (tag, new object[] { new byte[] { 1, 4, 0, 0 } })),
                (TiffTag.COLORMATRIX1, [9, Enumerable.Range(0, 9).Select(at => gamut.FromXyz[at % 3, at / 3]).ToArray()]),
                (TiffTag.CALIBRATIONILLUMINANT1, [(short)21]),
                (TiffTag.ASSHOTNEUTRAL, [3, s_neutral]),
                .. file.Exposure.Map(static stops => (TiffTag.BASELINEEXPOSURE, new object[] { stops })).ToSeq(),
                .. file.FocalLength.Map(static focal => (TiffTag.EXIF_FOCALLENGTH, new object[] { (float)focal.Millimeters })).ToSeq(),
                .. file.Aperture.Map(static stop => (TiffTag.EXIF_FNUMBER, new object[] { stop })).ToSeq(),
            ], s_optics));

    // --- [FLOATING_POINT]

    private static IO<Tiff> Opened(Stream stream, string name, string mode)
        => use(IO.lift(() => Optional(Tiff.ClientOpen(name, mode, stream, new BorrowedTiffStream())).ToFin(Fault.Of(ImagingReason.Refused, name))));

    internal static IO<Option<PixelFrame>> Floating(Stream stream, string path)
        => (from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
            from tiff in Opened(stream, path, "r")
            from layout in IO.lift(TiffLayout.Of(tiff, path))
            from extent in IO.lift(PixelExtent.Validated(layout.Width, layout.Height))
            let encoding = Optional(tiff.GetField(TiffTag.ICCPROFILE)).Filter(static held => held.Length > 1).Map(static held => new IccProfile(held[1].GetBytes()))
                .Match(Some: ColorEncoding.Of, None: static () => Some(new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear())))
            from frame in encoding.Traverse(held => PixelFrame.Filled(extent, new PixelContent.Colors(layout.Associated ? AlphaConvention.Associated : AlphaConvention.Straight, Some(held)), canvas =>
                IO.lift(() => canvas.Span.Fill(Vector4.UnitW)).Bind(_ => tiff.GetFieldDefaulted(TiffTag.BITSPERSAMPLE)[0].ToInt() switch {
                    16 => Blocks<Half>(path, layout, canvas),
                    32 => Blocks<float>(path, layout, canvas),
                    64 => Blocks<double>(path, layout, canvas),
                    var bits => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, (path, bits))),
                }))).As()
            from oriented in frame.Traverse(held => Oriented(held, (ushort)tiff.GetFieldDefaulted(TiffTag.ORIENTATION)[0].ToInt())).As()
            select oriented).Bracket();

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

    private static IO<Unit> Blocks<T>(string path, TiffLayout layout, Memory2D<Vector4> canvas) where T : unmanaged, INumberBase<T>
        => Kernels.Banded(
            [.. (from plane in Enumerable.Range(0, layout.Planes)
                 from top in Enumerable.Sequence(0, layout.Height - 1, layout.Cell.Height)
                 from left in Enumerable.Sequence(0, layout.Width - 1, layout.Cell.Width)
                 select (Plane: plane, Top: top, Left: left)).Index()],
            from stream in use(() => File.OpenRead(path))
            from tiff in Opened(stream, path, "r")
            select (Tiff: tiff, Bytes: new byte[layout.Bytes], Samples: new float[layout.Bytes / Unsafe.SizeOf<T>()]),
            (held, block) => Fault.Unless(
                (held.Tiff.IsTiled() ? held.Tiff.ReadEncodedTile(block.Index, held.Bytes, 0, -1) : held.Tiff.ReadEncodedStrip(block.Index, held.Bytes, 0, -1)) >= 0,
                ImagingReason.Refused, path, block.Index).Map(_ => {
                    (int plane, int top, int left) = block.Item;
                    int count = int.Min(layout.Cell.Width, layout.Width - left);
                    TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(held.Bytes), held.Samples);
                    return layout.Lanes.Filter(lane => lane.Sample / layout.Interleaved == plane).Iter(lane => Range(0, int.Min(layout.Cell.Height, layout.Height - top)).Iter(row =>
                        held.Samples.AsSpan(row * layout.Cell.Width * layout.Interleaved, count * layout.Interleaved).AsSpan2D(count, layout.Interleaved).GetColumn(lane.Sample % layout.Interleaved)
                            .CopyTo(MemoryMarshal.Cast<Vector4, float>(canvas.Span.GetRowSpan(top + row).Slice(left, count)).AsSpan2D(count, 4).GetColumn(lane.Component))));
                }));

    // --- [STRIPS]

    internal static Fin<Seq<(TiffTag Tag, object[] Values)>> RgbFields(Option<ColorEncoding> encoding, FileMetadata metadata)
        => encoding.Traverse(held => held.Icc(metadata.Created).ToFin(Fault.Of(ImagingReason.Unsupported, held))).As().Map(Seq<(TiffTag Tag, object[] Values)> (profile) =>
            [(TiffTag.PHOTOMETRIC, [Photometric.RGB]), .. profile.Map(static held => held.ToByteArray()).Map(static bytes => (TiffTag.ICCPROFILE, new object[] { bytes.Length, bytes })).ToSeq()]);

    private static Fin<Unit> Directed(Tiff tiff, Seq<(TiffTag Tag, object[] Values)> directory)
        => directory.TraverseM(field => Fault.Unless(tiff.SetField(field.Tag, field.Values), ImagingReason.Refused, field.Tag)).As().Map(static _ => unit);

    internal static IO<Unit> Strips(
        Stream stream, PixelFrame frame, OutputDepth depth, int channels, Compression compression, FileMetadata metadata, Seq<(TiffTag Tag, object[] Values)> fields, Seq<TiffFieldInfo> custom) {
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
            .. metadata.Zone.Map(static zone => (OffsetTime, new object[] { zone })).ToSeq(),
            .. metadata.Description.Map(static text => (TiffTag.IMAGEDESCRIPTION, new object[] { Encoding.Latin1.GetString(Encoding.UTF8.GetBytes(text)) })).ToSeq(),
            .. metadata.Density.ToSeq().Bind(static density => Seq(
                (TiffTag.XRESOLUTION, new object[] { (float)density }),
                (TiffTag.YRESOLUTION, new object[] { (float)density }),
                (TiffTag.RESOLUTIONUNIT, new object[] { ResUnit.INCH }))),
            (TiffTag.COMPRESSION, [compression]),
            .. compression is Compression.NONE ? [] : Seq((TiffTag.PREDICTOR, new object[] { depth.Predictor })),
            .. fields,
        ];
        long line = ((long)frame.Extent.Width * channels * depth.Bits + 7) / 8;
        long stored = line * frame.Extent.Height * 65 / 64 + fields.AsEnumerable().SelectMany(static field => field.Values).OfType<byte[]>().Sum(static long (byte[] bytes) => bytes.Length) + (1L << 20);
        return (from tiff in Opened(stream, nameof(Tiff), stored > uint.MaxValue ? "w8" : "w")
                from merged in IO.lift(() => tiff.MergeFieldInfo([.. custom, s_zone], custom.Count + 1))
                from described in IO.lift(Directed(tiff, directory))
                from sized in IO.lift(Fault.Unless(line == tiff.ScanlineSize(), ImagingReason.Oversize, (frame.Extent, depth, channels)))
                let rows = (int)long.Clamp((1 << 18) / line, 1, frame.Extent.Height)
                from stripped in IO.lift(Fault.Unless(tiff.SetField(TiffTag.ROWSPERSTRIP, rows), ImagingReason.Refused, TiffTag.ROWSPERSTRIP))
                from written in Kernels.Ordered(
                    (frame.Extent.Height + rows - 1) / rows,
                    (strip, destination) => {
                        using Stream coded = compression is Compression.NONE ? destination.AsStream() : new ZLibStream(destination.AsStream(), CompressionLevel.Optimal);
                        using MemoryOwner<float> samples = MemoryOwner<float>.Allocate(frame.Extent.Width * channels);
                        using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate((int)line);
                        using MemoryOwner<byte> scratch = MemoryOwner<byte>.Allocate((int)line);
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
                        return ValueTask.FromResult(Fault.Unless(tiff.WriteRawStrip(strip, bytes.Array, bytes.Offset, bytes.Count) >= 0, ImagingReason.Refused, nameof(Tiff), strip));
                    })
                from flushed in IO.lift(() => Fault.Unless(tiff.Flush(), ImagingReason.Refused, frame.Extent))
                select flushed).Bracket();
    }
}
