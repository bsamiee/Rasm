using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Text;
using BitMiracle.LibTiff.Classic;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Pixels;
using SixLabors.ImageSharp.Advanced;
using SixLabors.ImageSharp.Formats;
using SixLabors.ImageSharp.Metadata.Profiles.Exif;
using SixLabors.ImageSharp.PixelFormats;
using SixLabors.ImageSharp.Processing;
using TinyEXR;
using TinyEXR.IO;

namespace Rasm.Imaging.Files;

// --- [MODELS] --------------------------------------------------------------------------

public abstract partial record ImageFile {

    // --- [READING]

    private static readonly ReaderOptions Whole = new(new ReaderLimits(
        maximumHeaderByteCount: long.MaxValue, maximumParts: int.MaxValue, maximumAttributesPerPart: int.MaxValue, maximumTotalAttributes: int.MaxValue,
        maximumChannelsPerPart: int.MaxValue, maximumAttributeByteCount: int.MaxValue, maximumTotalAttributeByteCount: long.MaxValue, maximumBlocksPerPart: int.MaxValue,
        maximumTotalBlocks: long.MaxValue, maximumOffsetTableByteCount: long.MaxValue, maximumDimension: long.MaxValue, maximumCompressedBlockByteCount: int.MaxValue,
        maximumUncompressedBlockByteCount: int.MaxValue, maximumMaterializedByteCount: long.MaxValue, maximumDeepSampleCount: long.MaxValue));
    private static readonly FrozenDictionary<string, (int Family, int Component)> Roles = new (string Name, int Family, int Component)[] {
        ("R", 0, 0), ("Red", 0, 0), ("G", 0, 1), ("Green", 0, 1), ("B", 0, 2), ("Blue", 0, 2), ("A", 0, 3), ("Alpha", 0, 3),
        ("X", 1, 0), ("Y", 1, 1), ("Z", 1, 2), ("Depth", 1, 2), ("W", 1, 3),
        ("U", 2, 0), ("V", 2, 1),
    }.ToFrozenDictionary(static row => row.Name, static row => (row.Family, row.Component), StringComparer.OrdinalIgnoreCase);

    public static IO<PixelFrame> Read(string path, Option<string> layer = default) =>
        (from stream in use(() => new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16, FileOptions.Asynchronous))
         from exr in IO.lift(() => Claimed(stream))
         from read in exr ? Loaded(stream, layer) : Decoded(stream, path)
         select read)
            .Bracket()
            | @catch(static error => error.IsExceptional, error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.Unreadable, path, inner: error)));

    private static bool Claimed(Stream stream) {
        Span<byte> magic = stackalloc byte[sizeof(uint)];
        int count = stream.ReadAtLeast(magic, magic.Length, throwOnEndOfStream: false);
        stream.Position = 0;
        return ExrFile.IsExr(magic[..count]);
    }

    // --- [EXR]

    private static IO<PixelFrame> Loaded(Stream stream, Option<string> layer) =>
        (from source in use(() => new StreamDataSource(stream, leaveOpen: true))
         from reader in use(() => ExrReader.OpenAsyncSource(source, Whole))
         from parsed in IO.liftVAsync(environment => reader.ParseHeaderAsync(environment.Token))
         from chosen in IO.lift(Opened(parsed).Bind(_ => Chosen(toSeq(Range(0, reader.NumParts)).Map(reader.GetHeader), layer)))
         from part in IO.liftVAsync(environment => reader.ReadPartAsync(chosen.Index, environment.Token))
         from read in IO.lift(Opened(part.Operation).Bind(_ => Optional(part.Value).ToFin(Fault.Of(ImagingReason.Refused, part.Status))).Bind(held => Layer(held, chosen.Channels)))
         select read).Bracket();

    private static Fin<Unit> Opened(ReaderResult result) =>
        result.IsSuccess ? unit : Fault.Of(ImagingReason.Refused, result.Status, inner: Optional(result.Error).Map(Error.New));

    private static Fin<(int Index, Seq<(Channel Channel, string Name)> Channels)> Chosen(Seq<Header> headers, Option<string> layer) =>
        headers.Map(static (header, index) => (Index: index, Header: header))
            .Bind(part => LayersOf(part.Header).Filter(held => layer.IsNone || held.Layer == layer).Map(held => (part.Index, part.Header, held.Channels)))
            .Filter(static held => Rows(held.Channels.Map(static channel => channel.Name)).IsSome) switch {
                var answering => answering.Find(static held => !held.Header.IsDeep).Map(static held => (held.Index, held.Channels))
                    .ToFin(answering.Head.Match(Some: static held => Fault.Of(ImagingReason.Unsupported, held.Header.Name), None: () => Fault.Of(ImagingReason.Empty, layer))),
            };

    private static Seq<(Option<string> Layer, Seq<(Channel Channel, string Name)> Channels)> LayersOf(Header header) =>
        toSeq(toSeq(header.Channels)
            .Map(static channel => (Channel: channel, Dot: channel.Name.LastIndexOf('.')))
            .GroupBy(static held => held.Dot > 0 ? Some(held.Channel.Name[..held.Dot]) : Option<string>.None)
            .OrderBy(static layer => layer.Key.IsSome)
            .Select(static layer => (Layer: layer.Key, Channels: toSeq(layer.Select(static held => (held.Channel, Name: held.Channel.Name[(held.Dot + 1)..]))))));

    private static Option<(Seq<(int Component, int Channel)> Rows, bool Associated)> Rows(Seq<string> names) =>
        toSeq(names.Choose(static (channel, name) => Roles.TryGetValue(name, out (int Family, int Component) role) ? Some((role.Family, role.Component, Channel: channel)) : None)
            .OrderBy(static row => row.Family)
            .DistinctBy(static row => row.Component)) switch {
                [] => None,
                var filled => Some((
                    (filled.Filter(static row => row.Component < 3) is [var lone]
                        ? filled + Seq(0, 1, 2).Filter(component => component != lone.Component).Map(component => lone with { Component = component })
                        : filled).Map(static row => (row.Component, row.Channel)),
                    filled.Exists(static row => row is { Family: 0, Component: 3 }))),
            };

    private static Fin<PixelFrame> Layer(Part part, Seq<(Channel Channel, string Name)> channels) =>
        from level in (part.GetLevel(0, 0) is FlatLevel flat ? Some(flat) : None).ToFin(Fault.Of(ImagingReason.Unsupported, part.Header.Name))
        let kept = new Part(
            new Header(
                PartType.Scanline, part.Header.DataWindow,
                channels.Map(static held => new Channel(held.Name, held.Channel.PixelType, held.Channel.XSampling, held.Channel.YSampling, held.Channel.PerceptuallyLinear)),
                displayWindow: part.Header.DisplayWindow, chromaticities: part.Header.Chromaticities),
            [new FlatLevel(0, 0, level.Region, channels.Map(held => new ChannelBuffer(held.Name, held.Channel.PixelType, level.GetChannel(held.Channel.Name).Data)))],
            isComplete: true)
        let samples = PartConversion.IsLuminanceChroma(kept) ? PartConversion.LuminanceChromaToRgbaFloat(kept) : PartConversion.ToInterleavedFloat(kept)
        let interop = toSeq(part.Header.Attributes).Find(static attribute => attribute is { Name: FileMetadata.InteropId, TypeName: "string" }).Map(static attribute => Encoding.UTF8.GetString(attribute.Data))
        from header in (
                Rows(toSeq(samples.ChannelNames)).ToFin(Fault.Of(ImagingReason.Empty, part.Header.Name)),
                PixelExtent.Validated(int.CreateSaturating(part.Header.DisplayWindow.Width), int.CreateSaturating(part.Header.DisplayWindow.Height)))
            .Apply(static (layout, extent) => (Layout: layout, Extent: extent))
            .As()
        let origin = new Point(part.Header.DataWindow.MinX - part.Header.DisplayWindow.MinX, part.Header.DataWindow.MinY - part.Header.DisplayWindow.MinY)
        let placed = Rectangle.Intersect(new Rectangle(origin, new Size(samples.Width, samples.Height)), new Rectangle(0, 0, header.Extent.Width, header.Extent.Height))
        select new PixelFrame(Point.Empty, header.Extent, header.Extent, block => {
            Span2D<Vector4> canvas = MemoryMarshal.Cast<float, Vector4>(block).AsSpan2D(header.Extent.Height, header.Extent.Width);
            canvas.Clear();
            for (int y = placed.Top; y < placed.Bottom; y++) {
                Span<Vector4> line = canvas.GetRowSpan(y)[placed.Left..placed.Right];
                ReadOnlySpan2D<float> source = samples.Data
                    .Slice((((y - origin.Y) * samples.Width) + (placed.Left - origin.X)) * samples.Channels, placed.Width * samples.Channels)
                    .AsSpan2D(placed.Width, samples.Channels);
                line.Fill(Vector4.UnitW);
                foreach ((int component, int channel) in header.Layout.Rows)
                    source.GetColumn(channel).CopyTo(MemoryMarshal.Cast<Vector4, float>(line).AsSpan2D(placed.Width, 4).GetColumn(component));
                if (header.Layout.Associated && interop != FileMetadata.InteropData)
                    Unassociated(line);
            }
        });

    // --- [RASTER]

    private static IO<PixelFrame> Decoded(Stream stream, string path) =>
        (from info in IO.liftAsync(environment => SixLabors.ImageSharp.Image.IdentifyAsync(Decoding(ColorProfileHandling.Preserve), stream, environment.Token))
         let cicp = Optional(info.Metadata.CicpProfile)
         let floating = toSeq(info.FrameMetadataCollection).Head.Exists(static frame =>
             frame.ExifProfile is { } exif && exif.TryGetValue(ExifTag.SampleFormat, out IExifValue<ushort[]>? format) && format.Value is [(ushort)SampleFormat.IEEEFP, ..])
         from rewound in IO.lift(() => stream.Seek(0, SeekOrigin.Begin))
         from frame in (
                 from image in floating
                     ? Tagged(stream, path)
                     : use(IO.liftAsync(environment => SixLabors.ImageSharp.Image.LoadAsync<RgbaVector>(
                         Decoding(cicp.IsSome ? ColorProfileHandling.Preserve : ColorProfileHandling.Convert), stream, environment.Token)))
                 from oriented in IO.lift(() => image.Mutate(static context => context.AutoOrient()))
                 from size in IO.lift(PixelExtent.Validated(image.Width, image.Height))
                 select new PixelFrame(Point.Empty, size, size, block => image.CopyPixelDataTo(MemoryMarshal.Cast<float, RgbaVector>(block))))
             .Bracket()
         select frame)
            | @catch(
                static error => error.HasException<SixLabors.ImageSharp.UnknownImageFormatException>() || error.HasException<NotSupportedException>(),
                error => IO.fail<PixelFrame>(Fault.Of(ImagingReason.UnknownFormat, path, inner: error)));

    private static IO<SixLabors.ImageSharp.Image<RgbaVector>> Tagged(Stream stream, string path) =>
        from tiff in use(IO.lift(() => Optional(BitMiracle.LibTiff.Classic.Tiff.ClientOpen(path, "r", stream, new BorrowedTiffStream())).ToFin(Fault.Of(ImagingReason.Refused, path))))
        from image in tiff.GetFieldDefaulted(TiffTag.BITSPERSAMPLE)[0].ToInt() switch {
            16 => Floated<Half>(tiff, path),
            32 => Floated<float>(tiff, path),
            64 => Floated<double>(tiff, path),
            var bits => IO.fail<SixLabors.ImageSharp.Image<RgbaVector>>(Fault.Of(ImagingReason.Unsupported, (path, bits))),
        }
        select image;

    private static IO<SixLabors.ImageSharp.Image<RgbaVector>> Floated<T>(BitMiracle.LibTiff.Classic.Tiff tiff, string path) where T : unmanaged, INumberBase<T> {
        (int width, int height, int samples) = (tiff.GetField(TiffTag.IMAGEWIDTH)[0].ToInt(), tiff.GetField(TiffTag.IMAGELENGTH)[0].ToInt(), tiff.GetFieldDefaulted(TiffTag.SAMPLESPERPIXEL)[0].ToInt());
        Photometric photometric = (Photometric)tiff.GetField(TiffTag.PHOTOMETRIC)[0].ToInt();
        bool separate = (PlanarConfig)tiff.GetFieldDefaulted(TiffTag.PLANARCONFIG)[0].ToInt() is PlanarConfig.SEPARATE;
        bool tiled = tiff.IsTiled();
        (int across, int down, int stride) = tiled
            ? (tiff.GetField(TiffTag.TILEWIDTH)[0].ToInt(), tiff.GetField(TiffTag.TILELENGTH)[0].ToInt(), tiff.TileRowSize())
            : (width, tiff.StripSize() / tiff.ScanlineSize(), tiff.ScanlineSize());
        int color = photometric is Photometric.RGB ? 3 : 1;
        int interleaved = separate ? 1 : samples;
        Seq<(int Sample, int Component)> sampled = [.. Seq(0, 1, 2).Map(component => (color is 3 ? component : 0, component)), .. samples > color ? Seq((color, 3)) : []];
        Seq<(int Plane, int Column, int Component)> rows = sampled.Map(held => separate ? (held.Sample, 0, held.Component) : (0, held.Sample, held.Component)).Strict();
        return photometric is not (Photometric.RGB or Photometric.MINISBLACK) || samples < color
            ? IO.fail<SixLabors.ImageSharp.Image<RgbaVector>>(Fault.Of(ImagingReason.Unsupported, (path, photometric, samples)))
            : from image in use(IO.lift(() => new SixLabors.ImageSharp.Image<RgbaVector>(width, height, new RgbaVector(0f, 0f, 0f, 1f))))
              from _ in IO.lift(Fin<Unit> (environment) => Filled(image, environment.Token))
              select image;

        Fin<Unit> Filled(SixLabors.ImageSharp.Image<RgbaVector> image, CancellationToken token) {
            byte[] block = new byte[tiled ? tiff.TileSize() : tiff.StripSize()];
            float[] values = new float[across * interleaved];
            Fin<Seq<Unit>> read = toSeq(
                    from top in Enumerable.Range(0, (height + down - 1) / down)
                    from left in Enumerable.Range(0, (width + across - 1) / across)
                    from plane in Enumerable.Range(0, separate ? samples : 1)
                    select (Top: top * down, Left: left * across, Plane: (short)plane))
                .TraverseM(at => Decoded(image, block, values, at, token))
                .As();
            if (tiff.GetFieldDefaulted(TiffTag.EXTRASAMPLES) is [_, { Value: ExtraSample[] and [ExtraSample.ASSOCALPHA, ..] }] && samples > color)
                image.ProcessPixelRows(Unassociated);
            ExifProfile oriented = new();
            oriented.SetValue(ExifTag.Orientation, (ushort)tiff.GetFieldDefaulted(TiffTag.ORIENTATION)[0].ToInt());
            image.Metadata.ExifProfile = oriented;
            return read.Map(static _ => unit);
        }

        Fin<Unit> Decoded(SixLabors.ImageSharp.Image<RgbaVector> image, byte[] block, float[] values, (int Top, int Left, short Plane) at, CancellationToken token) {
            if (token.IsCancellationRequested)
                return Errors.Cancelled;
            int index = tiled ? tiff.ComputeTile(at.Left, at.Top, 0, at.Plane) : tiff.ComputeStrip(at.Top, at.Plane);
            if ((tiled ? tiff.ReadEncodedTile(index, block, 0, -1) : tiff.ReadEncodedStrip(index, block, 0, -1)) < 0)
                return Fault.Of(ImagingReason.Refused, path, index);
            int count = int.Min(across, width - at.Left);
            for (int row = 0; row < int.Min(down, height - at.Top); row++) {
                TensorPrimitives.ConvertTruncating(MemoryMarshal.Cast<byte, T>(block.AsSpan(row * stride, count * interleaved * Unsafe.SizeOf<T>())), values.AsSpan(0, count * interleaved));
                Span2D<float> pixels = MemoryMarshal.Cast<RgbaVector, float>(image.DangerousGetPixelRowMemory(at.Top + row).Span.Slice(at.Left, count)).AsSpan2D(count, 4);
                foreach ((int _, int column, int component) in rows.Filter(held => held.Plane == at.Plane))
                    values.AsSpan(0, count * interleaved).AsSpan2D(count, interleaved).GetColumn(column).CopyTo(pixels.GetColumn(component));
            }
            return unit;
        }
    }

    private static DecoderOptions Decoding(ColorProfileHandling handling) =>
        new() { MaxFrames = 1, SegmentIntegrityHandling = SegmentIntegrityHandling.Strict, ColorProfileHandling = handling };

    // --- [ALPHA]

    private static void Associated(ReadOnlySpan<Vector4> straight, Span<Vector4> associated) {
        for (int x = 0; x < straight.Length; x++) {
            (Vector128<float> lanes, Vector128<float> alpha, Vector128<float> partial) = Partial(straight[x]);
            associated[x] = Vector128.ConditionalSelect(partial, lanes * alpha, lanes).AsVector4();
        }
    }

    private static void Unassociated(SixLabors.ImageSharp.PixelAccessor<RgbaVector> pixels) {
        for (int y = 0; y < pixels.Height; y++)
            Unassociated(MemoryMarshal.Cast<RgbaVector, Vector4>(pixels.GetRowSpan(y)));
    }

    private static void Unassociated(Span<Vector4> pixels) {
        for (int x = 0; x < pixels.Length; x++) {
            (Vector128<float> lanes, Vector128<float> alpha, Vector128<float> partial) = Partial(pixels[x]);
            pixels[x] = Vector128.ConditionalSelect(partial, lanes / alpha, lanes).AsVector4();
        }
    }

    private static (Vector128<float> Lanes, Vector128<float> Alpha, Vector128<float> Partial) Partial(Vector4 pixel) {
        Vector128<float> lanes = pixel.AsVector128();
        Vector128<float> alpha = Vector128.Shuffle(lanes, Vector128.Create(3));
        return (lanes, alpha, Vector128.GreaterThan(alpha, Vector128<float>.Zero) & Vector128.LessThan(alpha, Vector128<float>.One) & Vector128.Create(-1, -1, -1, 0).AsSingle());
    }
}
