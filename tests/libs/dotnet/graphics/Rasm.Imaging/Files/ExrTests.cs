using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using TinyEXR;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<ImageProbeGroup>]
public sealed class ExrTests(ImageProbeFixture probe, Fixtures fixtures) {
    private static readonly PixelContent.Colors s_linear = new(AlphaConvention.Straight, new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()));

    private static void AssertChannel(ExrChannelReport actual, string dtype, double[] expected) {
        Assert.Equal(dtype, actual.Dtype);
        Assert.Equal(expected, actual.Values);
    }

    // --- [SAMPLES]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task CroppedExrStoresAssociatedHalfColorAndFullPrecisionDepth(bool associated) {
        Point origin = new(2, 1);
        PixelExtent size = PixelExtent.Validated(3, 2).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(7, 5).ThrowIfFail();
        Vector4[] colors = associated
            ? [new(1f, 0.5f, -0.25f, 0.25f), new(0.5f, 3f, 5f, 0f), new(6f, -2f, 1f, 1f),
                new(1f, 0.5f, 0.125f, 0.5f), new(3f, 6f, 2f, 1f), new(1f, 1.25f, -0.5f, 0.125f)]
            : [new(4f, 2f, -1f, 0.25f), new(0.5f, 3f, 5f, 0f), new(6f, -2f, 1f, 1f),
                new(2f, 1f, 0.25f, 0.5f), new(3f, 6f, 2f, 1f), new(8f, 10f, -4f, 0.125f)];
        Vector4[] distances = [
            new(1.0001f, 0f, 0f, 0.25f), new(72719f, 0f, 0f, 0f), new(4.25f, 0f, 0f, 1f),
            new(13.625f, 0f, 0f, 1f), new(3.75f, 0f, 0f, 0.5f), new(9.375f, 0f, 0f, 0.125f),
        ];
        PixelFrame beauty = new(origin, size, extent, associated ? s_linear with { Alpha = AlphaConvention.Associated } : s_linear, PixelSamples.Fill(colors));
        PixelFrame depth = new(origin, size, extent, new PixelContent.Values(), PixelSamples.Fill(distances));
        ImageFile file = new ImageFile.Exr([new(None, beauty, ExrChannels.Rgba), new("depth", depth, ExrChannels.Z)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false);
        FileMetadata metadata = FileMetadata.Empty with { Fields = Map(("scene", "studio")) };
        string path = await fixtures.PathAsync("crop.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await file.Write(metadata, stream).RunAsync(cancellation);

        ExrReadReport report = await probe.ReadExrAsync(path, cancellation);
        ExrPartReport part = Assert.Single(report.Parts);
        Assert.Equal([2, 1], part.DataWindow[0]);
        Assert.Equal([4, 2], part.DataWindow[1]);
        Assert.Equal([0, 0], part.DisplayWindow[0]);
        Assert.Equal([6, 4], part.DisplayWindow[1]);
        Assert.Equal("lin_rec709_scene", part.Attributes["colorInteropID"].GetString());
        Assert.Equal("studio", part.Attributes["scene"].GetString());
        Assert.Equal(["A", "B", "G", "R", "depth.Z"], [.. part.Channels.Keys.Order(StringComparer.Ordinal)]);
        AssertChannel(part.Channels["R"], "float16", [1d, associated ? 0.5d : 0d, 6d, 1d, 3d, 1d]);
        AssertChannel(part.Channels["G"], "float16", [0.5d, associated ? 3d : 0d, -2d, 0.5d, 6d, 1.25d]);
        AssertChannel(part.Channels["B"], "float16", [-0.25d, associated ? 5d : 0d, 1d, 0.125d, 2d, -0.5d]);
        AssertChannel(part.Channels["A"], "float16", [0.25d, 0d, 1d, 0.5d, 1d, 0.125d]);
        AssertChannel(part.Channels["depth.Z"], "float32", [1.0001f, 72719f, 4.25f, 13.625f, 3.75f, 9.375f]);
    }

    [Fact]
    public async Task MaterialExrKeepsStraightColorAndAllFourNumericChannels() {
        Vector4[] colors = [new(2f, -0.25f, 0.5f, 0f), new(0.5f, 0.75f, 1f, 0.25f)];
        Vector4[] directions = [new(-0.5001220703125f, 0.25f, -0.125f, 0.125f), new(0.5f, -0.25f, 0.25f, 0.625f)];
        PixelFrame beauty = PixelFrame.Row(colors, s_linear).ThrowIfFail();
        PixelFrame direction = PixelFrame.Row(directions, new PixelContent.Values()).ThrowIfFail();
        ImageFile file = new ImageFile.Exr([new(None, beauty, ExrChannels.RgbOpacity), new("Direction", direction, ExrChannels.Xyzw)],
            OutputDepth.Float32, ExrCompression.Zip, Multipart: false);
        string path = await fixtures.PathAsync("material.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await file.Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ExrPartReport part = Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts);
        Assert.Equal(["B", "Direction.W", "Direction.X", "Direction.Y", "Direction.Z", "G", "R", "opacity"], [.. part.Channels.Keys.Order(StringComparer.Ordinal)]);
        AssertChannel(part.Channels["R"], "float32", [2d, 0.5d]);
        AssertChannel(part.Channels["opacity"], "float32", [0d, 0.25d]);
        AssertChannel(part.Channels["Direction.X"], "float32", [-0.5001220703125d, 0.5d]);
        AssertChannel(part.Channels["Direction.W"], "float32", [0.125d, 0.625d]);

        PixelFrame reopenedBeauty = await ImageFile.Read(path).RunAsync(cancellation);
        Assert.Equal(AlphaConvention.Straight, Assert.IsType<PixelContent.Colors>(reopenedBeauty.Content).Alpha);
        Assert.Equal(colors, MemoryMarshal.Cast<float, Vector4>(reopenedBeauty.Block).ToArray());
        PixelFrame reopenedDirection = await ImageFile.Read(path, "Direction").RunAsync(cancellation);
        Assert.IsType<PixelContent.Values>(reopenedDirection.Content);
        Assert.Equal(directions, MemoryMarshal.Cast<float, Vector4>(reopenedDirection.Block).ToArray());
    }

    public static TheoryData<ExrCompression, string> Compressions { get; } = new() {
        { ExrCompression.Uncompressed, "NO_COMPRESSION" },
        { ExrCompression.Rle, "RLE_COMPRESSION" },
        { ExrCompression.Zips, "ZIPS_COMPRESSION" },
        { ExrCompression.Zip, "ZIP_COMPRESSION" },
        { ExrCompression.Piz, "PIZ_COMPRESSION" },
        { ExrCompression.Pxr24, "PXR24_COMPRESSION" },
        { ExrCompression.B44, "B44_COMPRESSION" },
        { ExrCompression.B44A, "B44A_COMPRESSION" },
        { ExrCompression.Htj2k256, "HTJ2K256_COMPRESSION" },
        { ExrCompression.Htj2k32, "HTJ2K32_COMPRESSION" },
    };

    [Theory]
    [MemberData(nameof(Compressions), DisableDiscoveryEnumeration = true)]
    public async Task ExrStoresTheSelectedCompressionAndReopensFlatBlocksExactly(ExrCompression codec, string expected) {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Vector4[] samples = PixelSamples.Create(extent.Width, extent.Height, static at => {
            int block = at.X / 4 + 2 * (at.Y / 4);
            return new((block + 1) / 8f, (3 * block + 1) / 8f, (15 - 4 * block) / 8f, 1f);
        });
        PixelFrame frame = new(Point.Empty, extent, extent, s_linear, PixelSamples.Fill(samples));
        string path = await fixtures.PathAsync("compression.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Exr([new(None, frame, ExrChannels.Rgba)], OutputDepth.Float16, codec, Multipart: false).Write(FileMetadata.Empty, stream)
                .RunAsync(cancellation);

        ExrPartReport part = Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts);
        Assert.Equal(expected, part.Compression);
        Assert.Equal(samples.Select(static sample => (double)sample.X), part.Channels["R"].Values);
        Assert.Equal(samples.Select(static sample => (double)sample.Y), part.Channels["G"].Values);
        Assert.Equal(samples.Select(static sample => (double)sample.Z), part.Channels["B"].Values);
        Assert.Equal(samples.Select(static sample => (double)sample.W), part.Channels["A"].Values);
    }

    [Fact]
    public async Task IntegerExrIsRefusedBeforeAnyBytesLeaveTheWriter() {
        PixelFrame frame = PixelFrame.Row([new(2f, 0.5f, -0.25f, 1f)], s_linear).ThrowIfFail();
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(new ImageFile.Exr([new(None, frame, ExrChannels.Rgba)], OutputDepth.UInt16, ExrCompression.Zip, Multipart: false)
            .Write(FileMetadata.Empty, sink), ImagingReason.Unsupported);
        Assert.Equal(0L, sink.Length);
    }

    [Fact]
    public async Task EmptyExrIsRefusedAsHavingNoSamples() {
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(new ImageFile.Exr([], OutputDepth.Float16, ExrCompression.Zip, Multipart: false)
            .Write(FileMetadata.Empty, sink), ImagingReason.NoSamples);
    }

    [Fact]
    public async Task IntegerPlaneKeepsIdentifiersNoFloatCanHold() {
        uint[,] identifiers = { { 0u, 16_777_217u }, { 2_147_483_649u, uint.MaxValue } };
        PixelFrame plane = PixelFrame.Integers(identifiers, PixelExtent.Validated(2, 2).ThrowIfFail()).ThrowIfFail();
        string path = await fixtures.PathAsync("identifiers.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Exr([new("object", plane, ExrChannels.V)], OutputDepth.Float16, ExrCompression.Pxr24, Multipart: false).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ExrPartReport part = Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts);
        AssertChannel(part.Channels["object.V"], "uint32", [0d, 16_777_217d, 2_147_483_649d, 4_294_967_295d]);
        PixelFrame reopened = await ImageFile.Read(path, "object").RunAsync(cancellation);
        Assert.Equal(identifiers, Assert.Single(reopened.UInt32Samples.ToSeq()).ToArray());
    }

    // --- [REGIONS]

    [Fact]
    public async Task ARegionHoldsItsOwnRowsAndColumnsAcrossCompressedBlocks() {
        const int Width = 7;
        const int Height = 50;
        string path = await fixtures.PathAsync("region.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await probe.WriteExrAsync(path, ImmutableDictionary<string, object>.Empty.Add("compression", "zip"), ImmutableDictionary<string, ExrWriteChannel>.Empty
            .Add("V", new("float32", Height, Width, [.. Enumerable.Range(0, Width * Height).Select(static at => (double)at)])), cancellation);

        PixelFrame region = await ImageFile.Read(path, region: new Rectangle(5, 14, 9, 20)).RunAsync(cancellation);

        Assert.Equal((new Rectangle(5, 14, 2, 20), PixelExtent.Validated(Width, Height).ThrowIfFail()), (region.Window, region.Extent));
        Assert.Equal(Enumerable.Range(14, 20).SelectMany(static y => new[] { y * Width + 5f, y * Width + 6f }),
            MemoryMarshal.Cast<float, Vector4>(region.Block).ToArray().Select(static sample => sample.X));
        _ = await Expect.FailReasonAsync(ImageFile.Read(path, region: new Rectangle(7, 0, 4, 4)), ImagingReason.NoSamples);
    }

    [Fact]
    public async Task ASubsampledChannelFillsRowsOfTheNextBlock() {
        Header header = new(PartType.Scanline, new Box2i(0, 0, 3, 3), [new Channel("R", PixelType.Float, 2, 2)]);
        ChannelBuffer quarters = new("R", PixelType.Float, MemoryMarshal.AsBytes<float>([1f, 2f, 3f, 4f]));
        WriterResult<byte[]> written = ExrFile.SaveToMemory(new TinyEXR.Image([new Part(header, [new FlatLevel(0, 0, header.DataWindow, [quarters])], isComplete: true)]));
        Assert.True(written.IsSuccess, written.Error?.Message);

        PixelFrame region = await ImageFile.Read(new ImageLocation("quarters", written.Value), region: new Rectangle(1, 1, 2, 2)).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal([1f, 2f, 3f, 4f], MemoryMarshal.Cast<float, Vector4>(region.Block).ToArray().Select(static sample => sample.X));
    }

    [Fact]
    public async Task EachRowOfAPlainFileStartsWhereItsPlaneSaysAndAPackedFileNamesNone() {
        PixelExtent extent = PixelExtent.Validated(3, 4).ThrowIfFail();
        PixelFrame depth = new(Point.Empty, extent, extent, new PixelContent.Values(), PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.Index)));
        PixelFrame places = new(Point.Empty, extent, extent, new PixelContent.Values(), PixelSamples.Fill(extent.Width, extent.Height, static at => new(100f + at.Index, 200f + at.Index, 300f + at.Index, 1f)));
        byte[] plain = await WrittenAsync(ExrCompression.Uncompressed);

        Seq<ImmutableArray<long>> rows = Assert.Single((await RowsAsync(plain)).ToSeq());

        Assert.Equal(["place.X", "place.Y", "place.Z"], await ImageFile.Exr.Open(new("plain", plain), static file => IO.pure(Place(file).Channels)).RunAsync(TestContext.Current.CancellationToken));
        Assert.All(rows.Map(static (starts, lane) => (Starts: starts, Lane: lane)), row => Assert.Equal(Enumerable.Range(0, 4).Select(y => 100f * (row.Lane + 1) + 3 * y),
            row.Starts.Select(start => BitConverter.ToSingle(plain, (int)start))));
        Assert.True((await RowsAsync(await WrittenAsync(ExrCompression.Zip))).IsNone);
        Assert.True((await RowsAsync(plain[..^1])).IsNone);

        async Task<byte[]> WrittenAsync(ExrCompression compression) {
            await using MemoryStream stream = new();
            await new ImageFile.Exr([new("depth", depth, ExrChannels.Z), new("place", places, ExrChannels.Xyz)], OutputDepth.Float32, compression, Multipart: false)
                .Write(FileMetadata.Empty, stream).RunAsync(TestContext.Current.CancellationToken);
            return stream.ToArray();
        }

        static async Task<Option<Seq<ImmutableArray<long>>>> RowsAsync(byte[] file)
            => await ImageFile.Exr.Open(new("plain", file), static source => IO.lift(() => source.Rows(Place(source)))).RunAsync(TestContext.Current.CancellationToken);

        static ExrPlane Place(ExrSource file) => file.Planes.Single(static plane => plane.Name == Some("place"));
    }

    // --- [DAMAGE]

    [Fact]
    public async Task AnUnfinishedLayeredFileReadsWhereItIsWholeAndNamesItsBrokenTile() {
        const int Edge = 16;
        PixelExtent extent = PixelExtent.Validated(4 * Edge, 3 * Edge).ThrowIfFail();
        PixelContent.Colors light = s_linear with { Alpha = AlphaConvention.Associated };
        PixelFrame beauty = new(Point.Empty, extent, extent, light, PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.X, at.Y, 2f, 1f)));
        PixelFrame depth = new(Point.Empty, extent, extent, new PixelContent.Values(), PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.Index)));
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await using MemoryStream stream = new();
        await new ImageFile.Exr([new("beauty", beauty, ExrChannels.Rgba), new("depth", depth, ExrChannels.Z)], OutputDepth.Float32, ExrCompression.Zip, Multipart: false) {
            Tiles = Some(new ExrTiles(Edge)),
        }.Write(FileMetadata.Empty, stream).RunAsync(cancellation);
        string path = await fixtures.PathAsync("unfinished.exr");
        await File.WriteAllBytesAsync(path, Unfinished(stream.ToArray(), broken: 5), cancellation);

        Rectangle region = new(10, 10, 20, 20);
        PixelFrame read = await ImageFile.Read(path, "beauty", region: region, partial: true).RunAsync(cancellation);

        Rectangle broken = new(Edge, Edge, 14, 14);
        Assert.Equal((region, extent), (read.Window, read.Extent));
        Assert.Equal([broken], read.Damage.Map(static held => held.Area));
        Assert.Equal(PixelSamples.Create(region.Width, region.Height, at => broken.Contains(region.X + at.X, region.Y + at.Y) ? Vector4.Zero : new(region.X + at.X, region.Y + at.Y, 2f, 1f)),
            MemoryMarshal.Cast<float, Vector4>(read.Block).ToArray());
        _ = await Expect.FailReasonAsync(ImageFile.Read(path, "beauty", region: region), ImagingReason.Damaged);
        Assert.True((await ImageFile.Read(path, "depth", region: new Rectangle(0, 0, 3 * Edge, Edge)).RunAsync(cancellation)).Damage.IsEmpty);
        Assert.Equal([new Rectangle(3 * Edge, 2 * Edge, Edge, Edge)], (await ImageFile.Read(path, "depth", region: new Rectangle(3 * Edge, Edge, Edge, 2 * Edge), partial: true)
            .RunAsync(cancellation)).Damage.Map(static held => held.Area));
    }

    private static byte[] Unfinished(byte[] file, int broken) {
        using ExrReader reader = ExrReader.OpenMemory(file);
        Assert.True(reader.ParseHeader().IsSuccess);
        BlockInfo[] blocks = [.. Enumerable.Range(0, reader.GetNumBlocks(0)).Select(index => reader.GetBlockInfo(0, index))];
        int table = sizeof(long) * blocks.Length;
        file.AsSpan((int)blocks[0].FileOffset - table, table).Clear();
        file.AsSpan((int)blocks[broken].FileOffset + blocks[broken].ChunkHeaderByteCount, sizeof(long)).Fill(byte.MaxValue);
        return file[..((int)blocks[^1].FileOffset + blocks[^1].ChunkHeaderByteCount + 1)];
    }

    [Theory]
    [InlineData("dwaa")]
    [InlineData("dwab")]
    public async Task DwaBlocksReadAsTheirOwnLibraryReadsThem(string compression) {
        const int Width = 40;
        const int Height = 70;
        string path = await fixtures.PathAsync("rendered.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await probe.WriteExrAsync(path, ImmutableDictionary<string, object>.Empty.Add("compression", compression),
            Seq(("R", "float16", 0.01d), ("G", "float16", 0.02d), ("B", "float16", 0.005d), ("depth.Z", "float32", 1.7d)).ToImmutableDictionary(static row => row.Item1,
                static row => new ExrWriteChannel(row.Item2, Height, Width, [.. Enumerable.Range(0, Width * Height).Select(at => row.Item3 * (at % Width + at / Width))]), StringComparer.Ordinal), cancellation);
        ImmutableDictionary<string, ExrChannelReport> stored = Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts).Channels.ToImmutableDictionary(StringComparer.Ordinal);

        PixelFrame color = await ImageFile.Read(path).RunAsync(cancellation);
        PixelFrame depth = await ImageFile.Read(path, "depth", region: new Rectangle(3, 30, 8, 9)).RunAsync(cancellation);

        Expect.Close([.. Enumerable.Range(0, Width * Height).Select(at => new Vector4((float)stored["R"].Values[at], (float)stored["G"].Values[at], (float)stored["B"].Values[at], 1f))],
            MemoryMarshal.Cast<float, Vector4>(color.Block), 1e-3f);
        Assert.Equal(PixelSamples.Create(8, 9, at => new((float)stored["depth.Z"].Values[(at.Y + 30) * Width + at.X + 3])).Select(static sample => sample.X),
            MemoryMarshal.Cast<float, Vector4>(depth.Block).ToArray().Select(static sample => sample.X));
    }

    // --- [LEVELS]

    [Fact]
    public async Task EachLevelAveragesAssociatedLightAndPicksWholeIdentifiers() {
        PixelExtent extent = PixelExtent.Validated(8, 4).ThrowIfFail();
        PixelFrame beauty = new(Point.Empty, extent, extent, s_linear,
            PixelSamples.Fill(extent.Width, extent.Height, static at => at.X % 2 is 0 ? new(4f, 2f * (at.X / 2), 1f, 0.5f) : new(900f, 900f, 900f, 0f)));
        PixelFrame identifiers = PixelFrame.Integers(new ReadOnlyMemory2D<uint>([.. Enumerable.Range(0, 32).Select(static at => 16_777_217u + (uint)at)], 4, 8), extent).ThrowIfFail();
        string path = await fixtures.PathAsync("levels.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Exr([new("beauty", beauty, ExrChannels.Rgba), new("object", identifiers, ExrChannels.V)], OutputDepth.Float32, ExrCompression.Zip, Multipart: true) {
                Tiles = Some(new ExrTiles(Edge: 2, Levels: true)),
            }.Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ImageReport half = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation, level: 1);
        Assert.Equal((4, 2, "float32"), (half.Width, half.Height, half.Dtype));
        double[] row = [1d, 0d, 0.25d, 0.25d, 1d, 0.5d, 0.25d, 0.25d, 1d, 1d, 0.25d, 0.25d, 1d, 1.5d, 0.25d, 0.25d];
        Assert.Equal(row.Concat(row), half.Pixels);
        ImageReport last = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation, level: 3);
        Assert.Equal([1d, 0.75d, 0.25d, 0.25d], last.Pixels);

        (Seq<int> levels, PixelFrame picked) = await ImageFile.Exr.Open(path, static file =>
            from plane in IO.lift(file.Planes.Find(static held => held.Name == Some("object")).ToFin(Errors.None))
            from frame in file.Read(plane, level: 1)
            select (file.Planes.Map(static held => held.Levels).Strict(), frame)).RunAsync(cancellation);
        Assert.Equal([4, 4], levels);
        Assert.Equal(PixelExtent.Validated(4, 2).ThrowIfFail(), picked.Extent);
        Assert.Equal(new[] { 0u, 2u, 4u, 6u, 16u, 18u, 20u, 22u }.Select(static at => 16_777_217u + at), Assert.Single(picked.UInt32Samples.ToSeq()).ToArray().Cast<uint>());
    }

    // --- [LAYERS]

    [Fact]
    public async Task LayersWrittenAsTheyAreProducedKeepTheirDeclaredOrder() {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelContent values = new PixelContent.Values();
        ImageFile.Exr file = new([new("near", PixelStream.Declared(extent, values), ExrChannels.V), new("far", PixelStream.Declared(extent, values), ExrChannels.V)],
            OutputDepth.Float32, ExrCompression.Zip, Multipart: true) { Attributes = [new HeaderAttribute("view", "string", "left"u8)] };
        string path = await fixtures.PathAsync("produced.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await file.Write(FileMetadata.Empty, stream, write => Produced(write, 1, [9f, 8f]).Bind(_ => Produced(write, 0, [1f, 2f]))).RunAsync(cancellation);

        ImmutableArray<ExrPartReport> parts = (await probe.ReadExrAsync(path, cancellation)).Parts;
        Assert.Equal(["near", "far"], parts.Select(static part => part.Name));
        Assert.Equal("left", parts[0].Attributes["view"].GetString());
        AssertChannel(parts[0].Channels["near.V"], "float32", [1d, 2d]);
        AssertChannel(parts[1].Channels["far.V"], "float32", [9d, 8d]);
        await using MemoryStream partial = new();
        _ = await Expect.FailReasonAsync(file.Write(FileMetadata.Empty, partial, write => Produced(write, 0, [1f, 2f])), ImagingReason.Refused);

        IO<Unit> Produced(Func<int, PixelStream, IO<Unit>> write, int layer, float[] samples)
            => write(layer, PixelStream.Mapped(extent, values, () => new ReadOnlySpan2D<float>(samples, 1, 2)));
    }

    [Fact]
    public async Task MultipartExrKeepsSeparateDataWindowsAndAvoidsLossyCompressionForData() {
        PixelExtent extent = PixelExtent.Validated(4, 3).ThrowIfFail();
        PixelExtent beautySize = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelExtent coordinateSize = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelFrame beauty = new(new Point(1, 0), beautySize, extent, s_linear,
            PixelSamples.Fill(beautySize.Width, beautySize.Height, static at => new(at.Index, 0.5f, 0.25f, 1f)));
        Vector4[] coordinates = [new(0.25f, -0.5f, 0.75f, 0.5f), new(72719.015625f, 2f, 3f, 0.25f)];
        PixelFrame data = new(new Point(0, 2), coordinateSize, extent, new PixelContent.Values(), PixelSamples.Fill(coordinates));
        Vector4[] directions = [new(-0.36f, 0.48f, 0.8f, 0.25f), new(0.48f, -0.36f, 0.8f, 0.5f)];
        PixelFrame normals = new(new Point(2, 1), coordinateSize, extent, new PixelContent.Values(), PixelSamples.Fill(directions));
        string path = await fixtures.PathAsync("parts.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Exr([new("beauty", beauty, ExrChannels.Rgba), new("coords", data, ExrChannels.Rgba), new("normals", normals, ExrChannels.Xyz)],
                OutputDepth.Float32, ExrCompression.Pxr24, Multipart: true).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ImmutableArray<ExrPartReport> parts = (await probe.ReadExrAsync(path, cancellation)).Parts;
        Assert.Collection(parts,
            part => {
                Assert.Equal(("beauty", "PXR24_COMPRESSION"), (part.Name, part.Compression));
                Assert.Equal([1, 0], part.DataWindow[0]);
                Assert.Equal([2, 1], part.DataWindow[1]);
            },
            part => {
                Assert.Equal(("coords", "ZIP_COMPRESSION"), (part.Name, part.Compression));
                Assert.Equal([0, 2], part.DataWindow[0]);
                Assert.Equal([1, 2], part.DataWindow[1]);
                Assert.Equal(new double[] { coordinates[0].X, coordinates[1].X }, part.Channels["coords.R"].Values);
            },
            part => {
                Assert.Equal(("normals", "ZIP_COMPRESSION"), (part.Name, part.Compression));
                Assert.Equal([2, 1], part.DataWindow[0]);
                Assert.Equal([3, 1], part.DataWindow[1]);
                Assert.Equal(["normals.X", "normals.Y", "normals.Z"], [.. part.Channels.Keys.Order(StringComparer.Ordinal)]);
                AssertChannel(part.Channels["normals.X"], "float32", [-0.36f, 0.48f]);
                AssertChannel(part.Channels["normals.Y"], "float32", [0.48f, -0.36f]);
                AssertChannel(part.Channels["normals.Z"], "float32", [0.8f, 0.8f]);
            });

        PixelFrame reopened = await ImageFile.Read(path, "coords").RunAsync(cancellation);
        Assert.Equal(new Rectangle(0, 2, 2, 1), reopened.Window);
        Assert.Equal(new PixelContent.Values(), reopened.Content);
        Assert.Equal(coordinates, MemoryMarshal.Cast<float, Vector4>(reopened.Block).ToArray());

        PixelFrame reopenedNormals = await ImageFile.Read(path, "normals").RunAsync(cancellation);
        Assert.Equal(new Rectangle(2, 1, 2, 1), reopenedNormals.Window);
        Assert.Equal(new PixelContent.Values(), reopenedNormals.Content);
        Assert.Equal([-0.36f, 0.48f, 0.8f, 1f, 0.48f, -0.36f, 0.8f, 1f], reopenedNormals.Block.ToArray());
    }

    [Fact]
    public async Task NamedExrLayerKeepsItsDataWindowAndEmissivePixels() {
        string path = await fixtures.PathAsync("offset.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ImmutableDictionary<string, object> header = new (string Key, object Value)[] {
            ("dataWindow", (int[][])[[4, -2], [6, -1]]),
            ("displayWindow", (int[][])[[5, -3], [8, -1]]),
            ("compression", "zip"),
        }.ToImmutableDictionary(static pair => pair.Key, static pair => pair.Value, StringComparer.Ordinal);
        ImmutableDictionary<string, ExrWriteChannel> channels = new (string Key, ExrWriteChannel Value)[] {
            ("R", new("float16", 2, 3, [31, 31, 31, 31, 31, 31])),
            ("beauty.R", new("float16", 2, 3, [7, 0.5, 3, 8, -0.5, 4])),
            ("beauty.G", new("float16", 2, 3, [8, 3, -2, 9, 1.25, -1])),
            ("beauty.B", new("float16", 2, 3, [9, 5, 6, 10, 1.5, 1.5])),
            ("beauty.A", new("float16", 2, 3, [1, 0, 1, 1, 0.25, 0.5])),
        }.ToImmutableDictionary(static pair => pair.Key, static pair => pair.Value, StringComparer.Ordinal);
        await probe.WriteExrAsync(path, header, channels, cancellation);

        PixelFrame frame = await ImageFile.Read(path, "beauty").RunAsync(cancellation);

        Assert.Equal((new Rectangle(-1, 1, 3, 2), PixelExtent.Validated(4, 3).ThrowIfFail()), (frame.Window, frame.Extent));
        Assert.Equal([
            7f, 8f, 9f, 1f, 0.5f, 3f, 5f, 0f, 3f, -2f, 6f, 1f,
            8f, 9f, 10f, 1f, -0.5f, 1.25f, 1.5f, 0.25f, 4f, -1f, 1.5f, 0.5f,
        ], frame.Block.ToArray());
    }

    [Fact]
    public async Task LayerDiscoverySurvivesATornScanlineAndListsEachChannelGroupOnce() {
        string path = await fixtures.PathAsync("torn.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ExrWriteChannel sample = new("float32", 1, 2, [1d, 2d]);
        ImmutableDictionary<string, ExrWriteChannel> channels = Seq("ink.R", "ink.G", "ink.B", "paper.R", "paper.G", "paper.B")
            .ToImmutableDictionary(static key => key, _ => sample, StringComparer.Ordinal);
        await probe.WriteExrAsync(path, [], channels, cancellation);
        await using (FileStream file = File.OpenWrite(path))
            file.SetLength(file.Length - 2);

        Assert.Equal(["ink", "paper"], (await ImageFile.Layers(path).RunAsync(cancellation)).Order(StringComparer.Ordinal), StringComparer.Ordinal);
    }

    [Theory]
    [InlineData(2, 1)]
    [InlineData(3, 0)]
    public async Task SinglePartExrRefusesChannelsWithIncompatibleWindows(int otherWidth, int otherX) {
        PixelExtent canvas = PixelExtent.Validated(4, 2).ThrowIfFail();
        PixelExtent left = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelExtent right = PixelExtent.Validated(otherWidth, 1).ThrowIfFail();
        PixelFrame beauty = new(Point.Empty, left, canvas, s_linear,
            PixelSamples.Fill(left.Width, left.Height, static at => new(at.Index + 0.25f)));
        PixelFrame values = new(new Point(otherX, 0), right, canvas, new PixelContent.Values(),
            PixelSamples.Fill(right.Width, right.Height, static at => new(at.Index + 2f)));
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(new ImageFile.Exr([new(None, beauty, ExrChannels.Rgba), new("depth", values, ExrChannels.Z)],
            OutputDepth.Float16, ExrCompression.Zip, Multipart: false).Write(FileMetadata.Empty, sink), ImagingReason.Mismatch);
        Assert.Equal(0L, sink.Length);
    }

    [Fact]
    public async Task NamedReadRefusesAMissingLayerEvenWhenDefaultChannelsArePresent() {
        string path = await fixtures.PathAsync("single.exr");
        ExrWriteChannel sample = new("float32", 1, 2, [1d, 2d]);
        await probe.WriteExrAsync(path, [],
            ImmutableDictionary<string, ExrWriteChannel>.Empty.Add("R", sample), TestContext.Current.CancellationToken);

        _ = await Expect.FailReasonAsync(ImageFile.Read(path, "missing"), ImagingReason.NoSamples);
    }

    // --- [METADATA]

    [Theory]
    [InlineData(345, -20700f)]
    [InlineData(-210, 12600f)]
    public async Task ExrStoresCaptureMetadataInTheFileHeader(int offsetMinutes, float secondsToUtc) {
        DateTimeOffset captured = new(2031, 1, 2, 0, 15, 5, TimeSpan.FromMinutes(offsetMinutes));
        FileMetadata written = FileMetadata.Empty with { Software = Some("Studio"), Created = Some(captured), Density = Some(143.5d), Fields = Map(("scene", "studio")) };
        PixelFrame frame = PixelFrame.Row([Vector4.One], s_linear).ThrowIfFail();
        string path = await fixtures.PathAsync("capture.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Exr([new(None, frame, ExrChannels.Rgba)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false)
                .Write(written, stream).RunAsync(cancellation);

        ExrPartReport part = Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts);
        Assert.Equal("2031:01:02 00:15:05", part.Attributes["capDate"].GetString());
        Assert.Equal(secondsToUtc, part.Attributes["utcOffset"].GetSingle());
        Assert.Equal(143.5f, part.Attributes["xDensity"].GetSingle());
        Assert.Equal("Studio", part.Attributes["Software"].GetString());
        Assert.Equal("studio", part.Attributes["scene"].GetString());
    }

    [Fact]
    public async Task ExrMetadataReopensAsTheMetadataItWasWrittenWith() {
        FileMetadata written = FileMetadata.Empty with {
            Software = Some("Studio"),
            Created = Some(new DateTimeOffset(2031, 1, 2, 0, 15, 5, TimeSpan.FromMinutes(-210))),
            Density = Some(143.5d),
            Fields = Map(("scene", "studio"), ("view", "Courtyard")),
        };
        PixelFrame frame = PixelFrame.Row([Vector4.One], s_linear).ThrowIfFail();
        string path = await fixtures.PathAsync("described.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Exr([new(None, frame, ExrChannels.Rgba)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false).Write(written, stream).RunAsync(cancellation);

        FileMetadata read = await ImageFile.Metadata(path).RunAsync(cancellation);
        Assert.Equal(written.Software, read.Software);
        Assert.Equal(written.Created.Map(static created => (created.DateTime, created.Offset)), read.Created.Map(static created => (created.DateTime, created.Offset)));
        Assert.Equal(written.Density, read.Density);
        Assert.Equal(written.Fields, read.Fields);
    }

    [Theory]
    [InlineData("capDate")]
    [InlineData("Software")]
    [InlineData("colorInteropID")]
    [InlineData("utcOffset")]
    [InlineData("xDensity")]
    [InlineData("compression")]
    [InlineData("chunkCount")]
    [InlineData("chromaticities")]
    [InlineData("version")]
    [InlineData("")]
    public async Task ExrRejectsReservedAndInvalidAttributeNamesBeforeWriting(string name) {
        PixelFrame frame = PixelFrame.Row([new(2f, 0.5f, 0.25f, 1f)], s_linear).ThrowIfFail();
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(new ImageFile.Exr([new(None, frame, ExrChannels.Rgba)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false)
            .Write(FileMetadata.Empty with { Fields = Map((name, "studio")) }, sink), ImagingReason.Refused);
        Assert.Equal(0L, sink.Length);
    }
}
