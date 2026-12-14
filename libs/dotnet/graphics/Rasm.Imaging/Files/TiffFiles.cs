using System.Drawing;
using System.IO.Compression;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp.Advanced;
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

public abstract partial record ImageFile {

    // --- [CASES]

    public sealed record Tiff(PixelFrame Frame, OutputDepth Depth, Option<ColorEncoding> Encoding, bool Alpha) : ImageFile {
        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => Alpha
                ? Strips<Vector4, Straight>(stream, Frame, Depth, Compression.ADOBE_DEFLATE, metadata, RgbFields(Encoding, metadata), [])
                : Strips<Vector3, Opaque>(stream, Frame, Depth, Compression.ADOBE_DEFLATE, metadata, RgbFields(Encoding, metadata), []);
    }

    public sealed record Dng(PixelFrame Frame, Gamut Gamut, string CameraModel, Option<float> Exposure, Option<UnitsNet.Length> FocalLength, Option<float> Aperture) : ImageFile {
        private static readonly float[] s_neutral = [1f, 1f, 1f];
        private static readonly Seq<TiffFieldInfo> s_optics = [
            new(TiffTag.EXIF_FNUMBER, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, "FNumber"),
            new(TiffTag.EXIF_FOCALLENGTH, 1, 1, TiffType.RATIONAL, FieldBit.Custom, okToChange: true, passCount: false, "FocalLength"),
        ];

        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => IO.lift(Fault.Unless(
                Exposure.ForAll(static stops => float.Abs(stops) < int.MaxValue) && FocalLength.ForAll(static focal => (double)focal.Millimeters is >= 0d and < int.MaxValue) && Aperture.ForAll(static stop => stop is >= 0f and < int.MaxValue),
                ImagingReason.Range, (Exposure, FocalLength, Aperture)))
            .Bind(_ => Strips<Vector3, Opaque>(stream, Frame, OutputDepth.Float32, Compression.NONE, metadata, [
                (TiffTag.SUBFILETYPE, [0]),
                (TiffTag.PHOTOMETRIC, [(Photometric)TiffPhotometricInterpretation.LinearRaw]),
                (TiffTag.UNIQUECAMERAMODEL, [CameraModel]),
                .. Seq(TiffTag.DNGVERSION, TiffTag.DNGBACKWARDVERSION).Map(static tag => (tag, new object[] { new byte[] { 1, 4, 0, 0 } })),
                (TiffTag.COLORMATRIX1, [9, Enumerable.Range(0, 9).Select(at => Gamut.FromXyz[at % 3, at / 3]).ToArray()]),
                (TiffTag.CALIBRATIONILLUMINANT1, [(short)21]),
                (TiffTag.ASSHOTNEUTRAL, [3, s_neutral]),
                .. Exposure.Map(static stops => (TiffTag.BASELINEEXPOSURE, new object[] { stops })).ToSeq(),
                .. FocalLength.Map(static focal => (TiffTag.EXIF_FOCALLENGTH, new object[] { (float)focal.Millimeters })).ToSeq(),
                .. Aperture.Map(static stop => (TiffTag.EXIF_FNUMBER, new object[] { stop })).ToSeq(),
            ], s_optics));
    }

    // --- [FLOATING_POINT]

    private static IO<BitMiracle.LibTiff.Classic.Tiff> Opened(Stream stream, string name, string mode)
        => use(IO.lift(() => Optional(BitMiracle.LibTiff.Classic.Tiff.ClientOpen(name, mode, stream, new BorrowedTiffStream())).ToFin(Fault.Of(ImagingReason.Refused, name))));

    private static IO<SixLabors.ImageSharp.Image<RgbaVector>> Floating(Stream stream, string path)
        => from tiff in Opened(stream, path, "r")
           from layout in IO.lift(TiffLayout.Of(tiff, path))
           from image in use(() => new SixLabors.ImageSharp.Image<RgbaVector>(layout.Width, layout.Height, new RgbaVector(0f, 0f, 0f, 1f)))
           from decoded in tiff.GetFieldDefaulted(TiffTag.BITSPERSAMPLE)[0].ToInt() switch {
               16 => Blocks<Half>(path, layout, image),
               32 => Blocks<float>(path, layout, image),
               64 => Blocks<double>(path, layout, image),
               var bits => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, (path, bits))),
           }
           from described in IO.lift(() => {
               ExifProfile oriented = new();
               oriented.SetValue(ExifTag.Orientation, (ushort)tiff.GetFieldDefaulted(TiffTag.ORIENTATION)[0].ToInt());
               image.Metadata.ExifProfile = oriented;
               return Optional(tiff.GetField(TiffTag.ICCPROFILE)).Filter(static held => held.Length > 1).Iter(held => image.Metadata.IccProfile = new IccProfile(held[1].GetBytes()));
           })
           from straight in when(layout.Associated, IO.lift(() => ignore(Parallel.For(0, layout.Height, y => Unassociated(MemoryMarshal.Cast<RgbaVector, Vector4>(image.DangerousGetPixelRowMemory(y).Span)))))).As()
           select image;

    private static IO<Unit> Blocks<T>(string path, TiffLayout layout, SixLabors.ImageSharp.Image<RgbaVector> image) where T : unmanaged, INumberBase<T>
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
                            .CopyTo(MemoryMarshal.Cast<RgbaVector, float>(image.DangerousGetPixelRowMemory(top + row).Span.Slice(left, count)).AsSpan2D(count, 4).GetColumn(lane.Component))));
                }));

    // --- [STRIPS]

    private static Seq<(TiffTag Tag, object[] Values)> RgbFields(Option<ColorEncoding> encoding, FileMetadata metadata) => [
        (TiffTag.PHOTOMETRIC, [Photometric.RGB]),
        .. encoding.Bind(held => held.Icc(metadata.Created)).Map(static profile => profile.ToByteArray()).Map(static bytes => (TiffTag.ICCPROFILE, new object[] { bytes.Length, bytes })).ToSeq(),
    ];

    private static IO<Unit> Strips<TSample, TKernel>(
        Stream stream, PixelFrame frame, OutputDepth depth, Compression compression, FileMetadata metadata, Seq<(TiffTag Tag, object[] Values)> fields, Seq<TiffFieldInfo> custom)
        where TSample : unmanaged where TKernel : struct, IKernel<Vector4, TSample> {
        int channels = Unsafe.SizeOf<TSample>() / sizeof(float);
        Seq<(TiffTag Tag, object[] Values)> directory = [
            (TiffTag.IMAGEWIDTH, [frame.Extent.Width]),
            (TiffTag.IMAGELENGTH, [frame.Extent.Height]),
            (TiffTag.BITSPERSAMPLE, [depth.Bits]),
            (TiffTag.SAMPLESPERPIXEL, [channels]),
            (TiffTag.SAMPLEFORMAT, [depth.Levels.IsSome ? SampleFormat.UINT : SampleFormat.IEEEFP]),
            (TiffTag.PLANARCONFIG, [PlanarConfig.CONTIG]),
            (TiffTag.ORIENTATION, [Orientation.TOPLEFT]),
            .. channels is 4 ? Seq((TiffTag.EXTRASAMPLES, new object[] { 1, new[] { (short)ExtraSample.UNASSALPHA } })) : [],
            (TiffTag.SOFTWARE, [metadata.Software]),
            (TiffTag.DATETIME, [metadata.Stamp]),
            (TiffTag.XRESOLUTION, [(float)metadata.Density]),
            (TiffTag.YRESOLUTION, [(float)metadata.Density]),
            (TiffTag.RESOLUTIONUNIT, [ResUnit.INCH]),
            (TiffTag.COMPRESSION, [compression]),
            .. compression is Compression.NONE ? [] : Seq((TiffTag.PREDICTOR, new object[] { depth.Predictor })),
            .. fields,
        ];
        return (from tiff in Opened(stream, nameof(Tiff), "w")
                from merged in IO.lift(() => tiff.MergeFieldInfo([.. custom], custom.Count))
                from described in IO.lift(directory.TraverseM(field => Fault.Unless(tiff.SetField(field.Tag, field.Values), ImagingReason.Refused, field.Tag)).As())
                let line = tiff.ScanlineSize()
                from sized in IO.lift(Fault.Unless(line > 0, ImagingReason.Oversize, (frame.Extent, depth, channels)))
                let rows = int.Clamp((1 << 18) / line, 1, frame.Extent.Height)
                from stripped in IO.lift(Fault.Unless(tiff.SetField(TiffTag.ROWSPERSTRIP, rows), ImagingReason.Refused, TiffTag.ROWSPERSTRIP))
                from written in Kernels.Ordered(
                    (frame.Extent.Height + rows - 1) / rows,
                    (strip, destination) => {
                        using Stream coded = compression is Compression.NONE ? destination.AsStream() : new ZLibStream(destination.AsStream(), CompressionLevel.Optimal);
                        using MemoryOwner<TSample> samples = MemoryOwner<TSample>.Allocate(frame.Extent.Width);
                        using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(line);
                        using MemoryOwner<byte> scratch = MemoryOwner<byte>.Allocate(line);
                        Range(strip * rows, int.Min(rows, frame.Extent.Height - (strip * rows))).Iter(y => {
                            frame.Scanline(y, samples.Span, default(TKernel));
                            depth.Encode(MemoryMarshal.Cast<TSample, float>(samples.Span), encoded.Span);
                            coded.Write((compression is Compression.NONE ? encoded.Memory : depth.Predicted(encoded.Memory, channels, scratch.Memory)).Span);
                        });
                    },
                    (strip, coded, _) => ValueTask.FromResult(coded.DangerousGetArray() switch {
                        var bytes => Fault.Unless(tiff.WriteRawStrip(strip, bytes.Array, bytes.Offset, bytes.Count) >= 0, ImagingReason.Refused, nameof(Tiff), strip),
                    }))
                from flushed in IO.lift(() => Fault.Unless(tiff.Flush(), ImagingReason.Refused, frame.Extent))
                select flushed).Bracket();
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class BorrowedTiffStream : TiffStream {
    public override void Close(object clientData) { }
}
