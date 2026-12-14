using System.Drawing;
using System.IO.Compression;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.Formats.Tiff.Constants;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.Metadata.Profiles.Icc;
using SixLabors.ImageSharp.PixelFormats;
using UnitsNet;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class RowPredictor {
    public static readonly RowPredictor Kept = new(Predictor.NONE, static (row, _, predicted) => row.CopyTo(predicted));
    public static readonly RowPredictor Bytes = new(Predictor.HORIZONTAL, Differences<byte>);
    public static readonly RowPredictor Words = new(Predictor.HORIZONTAL, Differences<ushort>);
    public static readonly RowPredictor Halves = new(Predictor.FLOATINGPOINT, PlaneDifferences<Half>);
    public static readonly RowPredictor Singles = new(Predictor.FLOATINGPOINT, PlaneDifferences<float>);

    public Predictor Tag { get; }

    [UseDelegateFromConstructor]
    public partial void Apply(ReadOnlySpan<byte> row, int channels, Span<byte> predicted);

    public static RowPredictor Of(OutputDepth depth)
        => (depth.Levels.IsNone, depth.Bits) switch {
            (true, 16) => Halves,
            (true, _) => Singles,
            (false, 8) => Bytes,
            (false, 16) => Words,
            (false, _) => Kept,
        };

    private static void Differences<T>(ReadOnlySpan<byte> row, int channels, Span<byte> predicted) where T : unmanaged, INumberBase<T> {
        ReadOnlySpan<T> samples = MemoryMarshal.Cast<byte, T>(row);
        Span<T> differences = MemoryMarshal.Cast<byte, T>(predicted);
        samples[..channels].CopyTo(differences);
        TensorPrimitives.Subtract(samples[channels..], samples[..^channels], differences[channels..]);
    }

    private static unsafe void PlaneDifferences<T>(ReadOnlySpan<byte> row, int channels, Span<byte> predicted) where T : unmanaged {
        using SpanOwner<byte> planes = SpanOwner<byte>.Allocate(row.Length);
        fixed (byte* samples = row)
        fixed (byte* plane = planes.Span)
            ParallelHelper.For(0, sizeof(T), new BytePlane<T>(samples, plane, row.Length / sizeof(T)), int.MaxValue);
        Differences<byte>(planes.Span, channels, predicted);
    }

    private readonly unsafe struct BytePlane<T>(byte* samples, byte* planes, int count) : IAction where T : unmanaged {
        public void Invoke(int i) => new ReadOnlySpan2D<byte>(samples, count, sizeof(T), 0).GetColumn(i).CopyTo(new Span<byte>(planes + ((sizeof(T) - 1 - i) * count), count));
    }
}

[SmartEnum]
internal sealed partial class StripCoding {
    public static readonly StripCoding Plain = new(static _ => [(TiffTag.COMPRESSION, [Compression.NONE])], static _ => RowPredictor.Kept, static strip => strip);
    public static readonly StripCoding Deflated = new(
        static depth => [(TiffTag.COMPRESSION, [Compression.ADOBE_DEFLATE]), (TiffTag.PREDICTOR, [RowPredictor.Of(depth).Tag])],
        RowPredictor.Of,
        static strip => new ZLibStream(strip, CompressionLevel.Optimal, leaveOpen: true));

    [UseDelegateFromConstructor]
    public partial Seq<(TiffTag Tag, object[] Values)> Fields(OutputDepth depth);

    [UseDelegateFromConstructor]
    public partial RowPredictor Predictor(OutputDepth depth);

    [UseDelegateFromConstructor]
    public partial Stream Opened(Stream strip);
}

internal sealed record TiffBlocks(int Width, int Height, Size Cell, int Bytes, int Interleaved, int Planes, bool Tiled, Seq<(int Sample, int Component)> Lanes, bool Associated) {
    public int Columns => (Width + Cell.Width - 1) / Cell.Width;
    public int PlaneBlocks => Columns * ((Height + Cell.Height - 1) / Cell.Height);

    public static Fin<TiffBlocks> Of(Tiff tiff, string path) {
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
                (Photometric.MINISBLACK, >= 1) => Fin.Succ(1),
                _ => Fault.Of(ImagingReason.Unsupported, (path, photometric, samples)),
            }
            let alpha = (tiff.GetField(TiffTag.EXTRASAMPLES) is [_, { Value: ExtraSample[] extras }] ? toSeq(extras) : [])
                .Map((kind, index) => (Kind: kind, Sample: colors + index))
                .Find(held => held.Sample < samples && held.Kind is ExtraSample.ASSOCALPHA or ExtraSample.UNASSALPHA)
            select new TiffBlocks(
                width, height, cell, bytes, interleaved, samples / interleaved, tiff.IsTiled(),
                Seq(0, 1, 2).Map(component => (Sample: component % colors, Component: component)) + alpha.Map(static held => (held.Sample, Component: 3)).ToSeq(),
                alpha.Exists(static held => held.Kind is ExtraSample.ASSOCALPHA));
    }

    public int Read(Tiff tiff, int index, byte[] bytes) => Tiled ? tiff.ReadEncodedTile(index, bytes, 0, -1) : tiff.ReadEncodedStrip(index, bytes, 0, -1);

    public Unit Place(int index, ReadOnlyMemory<float> samples, SixLabors.ImageSharp.Image<RgbaVector> image) {
        (int plane, int block) = int.DivRem(index, PlaneBlocks);
        (int down, int across) = int.DivRem(block, Columns);
        (int top, int left) = (down * Cell.Height, across * Cell.Width);
        int count = int.Min(Cell.Width, Width - left);
        return Lanes.Filter(lane => lane.Sample / Interleaved == plane).Iter(lane => Range(0, int.Min(Cell.Height, Height - top)).Iter(row =>
            samples.Span.Slice(row * Cell.Width * Interleaved, count * Interleaved).AsSpan2D(count, Interleaved).GetColumn(lane.Sample % Interleaved)
                .CopyTo(MemoryMarshal.Cast<RgbaVector, float>(image.DangerousGetPixelRowMemory(top + row).Span.Slice(left, count)).AsSpan2D(count, 4).GetColumn(lane.Component))));
    }
}

public abstract partial record ImageFile {

    // --- [CASES]

    public sealed record Tiff(PixelFrame Frame, OutputDepth Depth, Option<ColorEncoding> Encoding, bool Alpha) : ImageFile {
        public override IO<Unit> Write(FileMetadata metadata, Stream stream)
            => Alpha
                ? Strips<Vector4, Straight>(stream, Frame, Depth, StripCoding.Deflated, metadata, RgbFields(Encoding, metadata), [])
                : Strips<Vector3, Opaque>(stream, Frame, Depth, StripCoding.Deflated, metadata, RgbFields(Encoding, metadata), []);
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
            .Bind(_ => Strips<Vector3, Opaque>(stream, Frame, OutputDepth.Float32, StripCoding.Plain, metadata, [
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
           from blocks in IO.lift(TiffBlocks.Of(tiff, path))
           from image in use(() => new SixLabors.ImageSharp.Image<RgbaVector>(blocks.Width, blocks.Height, new RgbaVector(0f, 0f, 0f, 1f)))
           from decoded in tiff.GetFieldDefaulted(TiffTag.BITSPERSAMPLE)[0].ToInt() switch {
               16 => Blocks<Half>(path, blocks, image),
               32 => Blocks<float>(path, blocks, image),
               64 => Blocks<double>(path, blocks, image),
               var bits => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, (path, bits))),
           }
           from described in IO.lift(() => {
               ExifProfile oriented = new();
               oriented.SetValue(ExifTag.Orientation, (ushort)tiff.GetFieldDefaulted(TiffTag.ORIENTATION)[0].ToInt());
               image.Metadata.ExifProfile = oriented;
               return Optional(tiff.GetField(TiffTag.ICCPROFILE)).Filter(static held => held.Length > 1).Iter(held => image.Metadata.IccProfile = new IccProfile(held[1].GetBytes()));
           })
           from straight in when(blocks.Associated, IO.lift(() => ParallelHelper.For(0, blocks.Height, new Unassociation(image)))).As()
           select image;

    private static IO<Unit> Blocks<T>(string path, TiffBlocks blocks, SixLabors.ImageSharp.Image<RgbaVector> image) where T : unmanaged, INumberBase<T>
        => Kernels.Banded(
            [.. Enumerable.Range(0, blocks.Planes * blocks.PlaneBlocks)],
            from stream in use(() => File.OpenRead(path))
            from tiff in Opened(stream, path, "r")
            from bytes in use(() => MemoryOwner<byte>.Allocate(blocks.Bytes))
            from samples in use(() => MemoryOwner<float>.Allocate(blocks.Bytes / Unsafe.SizeOf<T>()))
            select (Tiff: tiff, Bytes: bytes, Samples: samples),
            (held, index) => Fault.Unless(blocks.Read(held.Tiff, index, held.Bytes.DangerousGetArray().Array ?? []) >= 0, ImagingReason.Refused, path, index).Map(_ => {
                TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(held.Bytes.Span), held.Samples.Span);
                return blocks.Place(index, held.Samples.Memory, image);
            }));

    private readonly struct Unassociation(SixLabors.ImageSharp.Image<RgbaVector> image) : IAction {
        public void Invoke(int i) => Unassociated(MemoryMarshal.Cast<RgbaVector, Vector4>(image.DangerousGetPixelRowMemory(i).Span));
    }

    // --- [STRIPS]

    private static Seq<(TiffTag Tag, object[] Values)> RgbFields(Option<ColorEncoding> encoding, FileMetadata metadata) => [
        (TiffTag.PHOTOMETRIC, [Photometric.RGB]),
        .. encoding.Bind(held => held.Icc(metadata.Created)).Map(static profile => profile.ToByteArray()).Map(static bytes => (TiffTag.ICCPROFILE, new object[] { bytes.Length, bytes })).ToSeq(),
    ];

    private static IO<Unit> Strips<TSample, TKernel>(
        Stream stream, PixelFrame frame, OutputDepth depth, StripCoding coding, FileMetadata metadata, Seq<(TiffTag Tag, object[] Values)> fields, Seq<TiffFieldInfo> custom)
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
            .. coding.Fields(depth),
            .. fields,
        ];
        return (from tiff in Opened(stream, nameof(Tiff), "w")
                from merged in IO.lift(() => tiff.MergeFieldInfo([.. custom], custom.Count))
                from described in IO.lift(directory.TraverseM(field => Fault.Unless(tiff.SetField(field.Tag, field.Values), ImagingReason.Refused, field.Tag)).As())
                let line = tiff.ScanlineSize()
                from sized in IO.lift(Fault.Unless(line > 0, ImagingReason.Oversize, (frame.Extent, depth, channels)))
                let rows = int.Clamp((1 << 18) / line, 1, frame.Extent.Height)
                from stripped in IO.lift(Fault.Unless(tiff.SetField(TiffTag.ROWSPERSTRIP, rows), ImagingReason.Refused, TiffTag.ROWSPERSTRIP))
                let count = (frame.Extent.Height + rows - 1) / rows
                let wave = int.Min(count, 2 * Environment.ProcessorCount)
                from strips in toSeq(Range(0, wave)).TraverseM(_ => use(() => new ArrayPoolBufferWriter<byte>(rows * line))).As()
                from written in IO.lift(Fin<Unit> (environment) => toSeq(Enumerable.Sequence(0, count - 1, wave)).FoldM(unit, (Unit _, int first) => {
                    int coded = int.Min(wave, count - first);
                    ParallelHelper.For(0, coded, new StripAction<TSample, TKernel>(frame, depth, coding, line, rows, first, strips));
                    return guard(!environment.Token.IsCancellationRequested, Errors.Cancelled).ToFin().Bind(_ => Enumerable.Range(first, coded)
                        .Select(index => Written(tiff, index, strips[index - first].DangerousGetArray()))
                        .FirstOrDefault(static outcome => outcome.IsFail, unit));
                }).As())
                from flushed in IO.lift(() => Fault.Unless(tiff.Flush(), ImagingReason.Refused, frame.Extent))
                select flushed).Bracket();
    }

    private static Fin<Unit> Written(BitMiracle.LibTiff.Classic.Tiff tiff, int index, ArraySegment<byte> strip)
        => Fault.Unless(tiff.WriteRawStrip(index, strip.Array, strip.Offset, strip.Count) >= 0, ImagingReason.Refused, nameof(Tiff), index);

    private readonly struct StripAction<TSample, TKernel>(PixelFrame frame, OutputDepth depth, StripCoding coding, int line, int rows, int first, Seq<ArrayPoolBufferWriter<byte>> strips) : IAction
        where TSample : unmanaged where TKernel : struct, IKernel<Vector4, TSample> {
        public void Invoke(int i) {
            (int top, PixelFrame source, OutputDepth encoding, RowPredictor predictor) = ((first + i) * rows, frame, depth, coding.Predictor(depth));
            strips[i].Clear();
            using Stream coded = coding.Opened(strips[i].AsStream());
            using MemoryOwner<TSample> samples = MemoryOwner<TSample>.Allocate(frame.Extent.Width);
            using MemoryOwner<byte> encoded = MemoryOwner<byte>.Allocate(line);
            using MemoryOwner<byte> predicted = MemoryOwner<byte>.Allocate(line);
            Range(top, int.Min(rows, frame.Extent.Height - top)).Iter(y => {
                source.Scanline(y, samples.Span, default(TKernel));
                encoding.Encode(MemoryMarshal.Cast<TSample, float>(samples.Span), encoded.Span);
                predictor.Apply(encoded.Span, Unsafe.SizeOf<TSample>() / sizeof(float), predicted.Span);
                coded.Write(predicted.Span);
            });
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class BorrowedTiffStream : TiffStream {
    public override void Close(object clientData) { }
}
