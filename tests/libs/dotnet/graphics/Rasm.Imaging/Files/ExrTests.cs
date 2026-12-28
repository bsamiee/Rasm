using System.Collections.Immutable;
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
    private static readonly PixelContent.Colors s_linear = new(AlphaConvention.Straight, ColorEncoding.LinearSrgb);
    private static readonly PixelContent.Colors s_associated = s_linear with { Alpha = AlphaConvention.Associated };

    private static void AssertChannels(ExrPartReport part, string dtype, params (string Name, double[] Values)[] channels)
        => Assert.All(channels, channel => {
            Assert.Equal(dtype, part.Channels[channel.Name].Dtype);
            Assert.Equal(channel.Values, part.Channels[channel.Name].Values);
        });

    // --- [SAMPLES]

    [Fact]
    public async Task ACroppedFileHoldsAssociatedHalfColorBesideFullPrecisionDepth() {
        PixelExtent size = PixelExtent.Validated(3, 1).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(7, 5).ThrowIfFail();
        PixelFrame Cropped(PixelContent content, Vector4[] samples) => new(new Point(2, 1), size, extent, content, PixelSamples.Fill(samples));
        string path = await fixtures.PathAsync("crop.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new PictureFile.Exr([
            new(None, Cropped(s_linear, [new(4f, 2f, -1f, 0.25f), new(0.5f, 3f, 5f, 0f), new(8f, 10f, -4f, 0.125f)]), ExrChannels.Rgba),
            new("glow", Cropped(s_associated, [new(1f, 0.5f, -0.25f, 0.25f), new(0.5f, 3f, 5f, 0f), new(1f, 1.25f, -0.5f, 0.125f)]), ExrChannels.Rgba),
            new("depth", Cropped(new PixelContent.Values(), [new(1.0001f, 0f, 0f, 0.25f), new(72719f, 0f, 0f, 0f), new(9.375f, 0f, 0f, 0.125f)]), ExrChannels.Z),
        ], OutputDepth.Float16, ExrCompression.Zip, Multipart: false).Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ExrPartReport part = Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts);
        Assert.Equal([2, 1, 4, 1], part.DataWindow.SelectMany(static corner => corner));
        Assert.Equal([0, 0, 6, 4], part.DisplayWindow.SelectMany(static corner => corner));
        Assert.Equal("lin_rec709_scene", part.Attributes["colorInteropID"].GetString());
        Assert.Equal(9, part.Channels.Count);
        AssertChannels(part, "float16",
            ("R", [1d, 0d, 1d]), ("G", [0.5d, 0d, 1.25d]), ("B", [-0.25d, 0d, -0.5d]), ("A", [0.25d, 0d, 0.125d]),
            ("glow.R", [1d, 0.5d, 1d]), ("glow.G", [0.5d, 3d, 1.25d]), ("glow.B", [-0.25d, 5d, -0.5d]), ("glow.A", [0.25d, 0d, 0.125d]));
        AssertChannels(part, "float32", ("depth.Z", [1.0001f, 72719f, 9.375f]));
    }

    [Fact]
    public async Task MaterialExrKeepsStraightColorAndAllFourNumericChannels() {
        Vector4[] colors = [new(2f, -0.25f, 0.5f, 0f), new(0.5f, 0.75f, 1f, 0.25f)];
        Vector4[] directions = [new(-0.5001220703125f, 0.25f, -0.125f, 0.125f), new(0.5f, -0.25f, 0.25f, 0.625f)];
        string path = await fixtures.PathAsync("material.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new PictureFile.Exr([
            new(None, PixelFrame.Row(colors, s_linear).ThrowIfFail(), ExrChannels.RgbOpacity),
            new("Direction", PixelFrame.Row(directions, new PixelContent.Values()).ThrowIfFail(), ExrChannels.Xyzw),
        ], OutputDepth.Float32, ExrCompression.Zip, Multipart: false).Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ExrPartReport part = Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts);
        Assert.Equal(8, part.Channels.Count);
        AssertChannels(part, "float32",
            ("R", [2d, 0.5d]), ("opacity", [0d, 0.25d]), ("Direction.X", [-0.5001220703125d, 0.5d]), ("Direction.W", [0.125d, 0.625d]));
        PixelFrame color = await PictureFile.Read(path).RunAsync(cancellation);
        Assert.Equal(AlphaConvention.Straight, Assert.IsType<PixelContent.Colors>(color.Content).Alpha);
        Assert.Equal(colors, MemoryMarshal.Cast<float, Vector4>(color.Block).ToArray());
        PixelFrame direction = await PictureFile.Read(path, "Direction").RunAsync(cancellation);
        Assert.IsType<PixelContent.Values>(direction.Content);
        Assert.Equal(directions, MemoryMarshal.Cast<float, Vector4>(direction.Block).ToArray());
    }

    public static TheoryData<ExrCompression> Compressions => [.. ExrCompression.Items];

    [Theory]
    [MemberData(nameof(Compressions), DisableDiscoveryEnumeration = true)]
    public async Task ExrStoresTheSelectedCompressionAndReopensFlatBlocksExactly(ExrCompression codec) {
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        Vector4[] samples = PixelSamples.Create(extent.Width, extent.Height, static at => {
            int block = at.X / 4 + 2 * (at.Y / 4);
            return new((block + 1) / 8f, (3 * block + 1) / 8f, (15 - 4 * block) / 8f, 1f);
        });
        string path = await fixtures.PathAsync("compression.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new PictureFile.Exr([new(None, new PixelFrame(Point.Empty, extent, extent, s_linear, PixelSamples.Fill(samples)), ExrChannels.Rgba)],
            OutputDepth.Float16, codec, Multipart: false).Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ExrPartReport part = Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts);
        Assert.Equal($"{(codec == ExrCompression.Uncompressed ? "NO" : codec.Key.ToUpperInvariant())}_COMPRESSION", part.Compression);
        AssertChannels(part, "float16", [.. Seq("R", "G", "B", "A").Map((name, lane) => (name, samples.Select(sample => (double)sample[lane]).ToArray()))]);
    }

    [Fact]
    public async Task IntegerPlaneKeepsIdentifiersNoFloatCanHold() {
        ReadOnlyMemory2D<uint> identifiers = new([0u, 16_777_217u, 2_147_483_649u, uint.MaxValue], 2, 2);
        PixelFrame plane = PixelFrame.Integers(identifiers, PixelExtent.Validated(2, 2).ThrowIfFail()).ThrowIfFail();
        string path = await fixtures.PathAsync("identifiers.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new PictureFile.Exr([new("object", plane, ExrChannels.V)], OutputDepth.Float16, ExrCompression.Pxr24, Multipart: false)
            .Save(path, FileMetadata.Empty).RunAsync(cancellation);

        AssertChannels(Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts), "uint32", ("object.V", [0d, 16_777_217d, 2_147_483_649d, 4_294_967_295d]));
        Assert.Equal(identifiers.ToArray(), Assert.Single((await PictureFile.Read(path, "object").RunAsync(cancellation)).UInt32Samples.ToSeq()).ToArray());
    }

    // --- [BLOCKS]

    [Fact]
    public async Task ASubsampledChannelFillsRowsOfTheNextBlock() {
        Header header = new(PartType.Scanline, new Box2i(0, 0, 3, 3), [new Channel("R", PixelType.Float, 2, 2)]);
        ChannelBuffer quarters = new("R", PixelType.Float, MemoryMarshal.AsBytes<float>([1f, 2f, 3f, 4f]));
        WriterResult<byte[]> written = ExrFile.SaveToMemory(new TinyEXR.Image([new Part(header, [new FlatLevel(0, 0, header.DataWindow, [quarters])], isComplete: true)]));
        Assert.True(written.IsSuccess, written.Error?.Message);

        PixelFrame region = await PictureFile.Read(new ImageLocation("quarters", written.Value), region: new Rectangle(1, 1, 2, 2)).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal([1f, 2f, 3f, 4f], MemoryMarshal.Cast<float, Vector4>(region.Block).ToArray().Select(static sample => sample.X));
    }

    [Fact]
    public async Task EachRowOfAPlainFileStartsWhereItsPlaneSaysAndAPackedFileNamesNone() {
        PixelExtent extent = PixelExtent.Validated(3, 4).ThrowIfFail();
        PixelFrame depth = new(Point.Empty, extent, extent, new PixelContent.Values(), PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.Index)));
        PixelFrame places = new(Point.Empty, extent, extent, new PixelContent.Values(), PixelSamples.Fill(extent.Width, extent.Height, static at => new(100f + at.Index, 200f + at.Index, 300f + at.Index, 1f)));
        byte[] plain = await WrittenAsync(ExrCompression.Uncompressed);

        Seq<ImmutableArray<long>> rows = Assert.Single((await RowsAsync(plain)).ToSeq());

        Assert.Equal(3, rows.Count);
        Assert.All(rows.Map(static (starts, lane) => (Starts: starts, Lane: lane)), row => Assert.Equal(Enumerable.Range(0, 4).Select(y => 100f * (row.Lane + 1) + 3 * y),
            row.Starts.Select(start => BitConverter.ToSingle(plain, (int)start))));
        Assert.True((await RowsAsync(await WrittenAsync(ExrCompression.Zip))).IsNone);
        Assert.True((await RowsAsync(plain[..^1])).IsNone);

        async Task<byte[]> WrittenAsync(ExrCompression compression) {
            await using MemoryStream stream = new();
            await new PictureFile.Exr([new("depth", depth, ExrChannels.Z), new("place", places, ExrChannels.Xyz)], OutputDepth.Float32, compression, Multipart: false)
                .Write(FileMetadata.Empty, stream).RunAsync(TestContext.Current.CancellationToken);
            return stream.ToArray();
        }

        static async Task<Option<Seq<ImmutableArray<long>>>> RowsAsync(byte[] file)
            => await PictureFile.Exr.Open(new("plain", file), static source => IO.lift(() => source.Rows(source.Planes.Single(static plane => plane.Name == Some("place")))))
                .RunAsync(TestContext.Current.CancellationToken);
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
        ImmutableDictionary<string, ExrChannelReport> stored = Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts).Channels;

        PixelFrame color = await PictureFile.Read(path).RunAsync(cancellation);
        PixelFrame depth = await PictureFile.Read(path, "depth", region: new Rectangle(3, 30, 8, 9)).RunAsync(cancellation);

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

        await new PictureFile.Exr([new("beauty", beauty, ExrChannels.Rgba), new("object", identifiers, ExrChannels.V)], OutputDepth.Float32, ExrCompression.Zip, Multipart: true) {
            Tiles = Some(new ExrTiles(Edge: 2, Levels: true)),
        }.Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ImageReport half = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation, level: 1);
        Assert.Equal((4, 2, "float32"), (half.Width, half.Height, half.Dtype));
        double[] row = [1d, 0d, 0.25d, 0.25d, 1d, 0.5d, 0.25d, 0.25d, 1d, 1d, 0.25d, 0.25d, 1d, 1.5d, 0.25d, 0.25d];
        Assert.Equal(row.Concat(row), half.Pixels);
        ImageReport last = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation, level: 3);
        Assert.Equal([1d, 0.75d, 0.25d, 0.25d], last.Pixels);

        (Seq<int> levels, PixelFrame picked) = await PictureFile.Exr.Open(path, static file =>
            from plane in IO.lift(file.Planes.Find(static held => held.Name == Some("object")).ToFin(Errors.None))
            from frame in file.Read(plane, level: 1)
            select (file.Planes.Map(static held => held.Levels).Strict(), frame)).RunAsync(cancellation);
        Assert.Equal([4, 4], levels);
        Assert.Equal(PixelExtent.Validated(4, 2).ThrowIfFail(), picked.Extent);
        Assert.Equal(ImmutableArray.Create(0u, 2u, 4u, 6u, 16u, 18u, 20u, 22u).Select(static at => 16_777_217u + at), Assert.Single(picked.UInt32Samples.ToSeq()).ToArray().Cast<uint>());
    }

    // --- [LAYERS]

    [Fact]
    public async Task LayerDiscoverySurvivesATornScanlineAndListsEachChannelGroupOnce() {
        string path = await fixtures.PathAsync("torn.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await probe.WriteExrAsync(path, ImmutableDictionary<string, object>.Empty.Add("compression", "zip"), ImmutableArray.Create("ink.R", "ink.G", "ink.B", "paper.R", "paper.G", "paper.B")
            .ToImmutableDictionary(static name => name, static _ => new ExrWriteChannel("float32", 1, 2, [1d, 2d]), StringComparer.Ordinal), cancellation);
        await using (FileStream file = File.OpenWrite(path))
            file.SetLength(file.Length - 2);

        Assert.Equal(["ink", "paper"], (await PictureFile.Layers(path).RunAsync(cancellation)).Order(StringComparer.Ordinal), StringComparer.Ordinal);
    }

    [Fact]
    public async Task MultipartExrKeepsSeparateDataWindowsAndAvoidsLossyCompressionForData() {
        PixelExtent extent = PixelExtent.Validated(4, 3).ThrowIfFail();
        PixelExtent size = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelFrame beauty = new(new Point(1, 0), size, extent, s_linear, PixelSamples.Fill(size.Width, size.Height, static at => new(at.Index, 0.5f, 0.25f, 1f)));
        Vector4[] coordinates = [new(0.25f, -0.5f, 0.75f, 0.5f), new(72719.015625f, 2f, 3f, 0.25f)];
        PixelFrame data = new(new Point(0, 2), size, extent, new PixelContent.Values(), PixelSamples.Fill(coordinates));
        PixelFrame normals = new(new Point(2, 1), size, extent, new PixelContent.Values(), PixelSamples.Fill(new Vector4[] { new(-0.36f, 0.48f, 0.8f, 0.25f), new(0.48f, -0.36f, 0.8f, 0.5f) }));
        string path = await fixtures.PathAsync("parts.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new PictureFile.Exr([new("beauty", beauty, ExrChannels.Rgba), new("coords", data, ExrChannels.Rgba), new("normals", normals, ExrChannels.Xyz)],
            OutputDepth.Float32, ExrCompression.Pxr24, Multipart: true).Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ImmutableArray<ExrPartReport> parts = (await probe.ReadExrAsync(path, cancellation)).Parts;
        Assert.Equal([("beauty", "PXR24_COMPRESSION"), ("coords", "ZIP_COMPRESSION"), ("normals", "ZIP_COMPRESSION")], parts.Select(static part => (part.Name, part.Compression)));
        Assert.Equal([1, 0, 2, 0], parts[0].DataWindow.SelectMany(static corner => corner));
        Assert.Equal([0, 2, 1, 2], parts[1].DataWindow.SelectMany(static corner => corner));
        AssertChannels(parts[1], "float32", ("coords.R", [0.25d, 72719.015625d]));
        Assert.Equal([2, 1, 3, 1], parts[2].DataWindow.SelectMany(static corner => corner));
        Assert.Equal(3, parts[2].Channels.Count);
        AssertChannels(parts[2], "float32", ("normals.X", [-0.36f, 0.48f]), ("normals.Y", [0.48f, -0.36f]), ("normals.Z", [0.8f, 0.8f]));
        PixelFrame reopened = await PictureFile.Read(path, "coords").RunAsync(cancellation);
        Assert.Equal(new Rectangle(0, 2, 2, 1), reopened.Window);
        Assert.Equal(new PixelContent.Values(), reopened.Content);
        Assert.Equal(coordinates, MemoryMarshal.Cast<float, Vector4>(reopened.Block).ToArray());

        PixelFrame directions = await PictureFile.Read(path, "normals").RunAsync(cancellation);
        Assert.Equal((new Rectangle(2, 1, 2, 1), new PixelContent.Values()), (directions.Window, directions.Content));
        Assert.Equal([-0.36f, 0.48f, 0.8f, 1f, 0.48f, -0.36f, 0.8f, 1f], directions.Block.ToArray());
    }

    [Fact]
    public async Task ANamedLayerKeepsItsDataWindowAndEmissivePixelsAndAMissingOneIsNotTheDefault() {
        string path = await fixtures.PathAsync("offset.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await probe.WriteExrAsync(path,
            ImmutableDictionary<string, object>.Empty.Add("dataWindow", (int[][])[[4, -2], [6, -1]]).Add("displayWindow", (int[][])[[5, -3], [8, -1]]).Add("compression", "zip"),
            new (string Name, ImmutableArray<double> Values)[] {
                ("R", [31, 31, 31, 31, 31, 31]),
                ("beauty.R", [7, 0.5, 3, 8, -0.5, 4]),
                ("beauty.G", [8, 3, -2, 9, 1.25, -1]),
                ("beauty.B", [9, 5, 6, 10, 1.5, 1.5]),
                ("beauty.A", [1, 0, 1, 1, 0.25, 0.5]),
            }.ToImmutableDictionary(static row => row.Name, static row => new ExrWriteChannel("float16", 2, 3, row.Values), StringComparer.Ordinal),
            cancellation);

        PixelFrame frame = await PictureFile.Read(path, "beauty").RunAsync(cancellation);

        Assert.Equal((new Rectangle(-1, 1, 3, 2), PixelExtent.Validated(4, 3).ThrowIfFail()), (frame.Window, frame.Extent));
        Assert.Equal([
            7f, 8f, 9f, 1f, 0.5f, 3f, 5f, 0f, 3f, -2f, 6f, 1f,
            8f, 9f, 10f, 1f, -0.5f, 1.25f, 1.5f, 0.25f, 4f, -1f, 1.5f, 0.5f,
        ], frame.Block.ToArray());
        _ = await Expect.FailReasonAsync(PictureFile.Read(path, "missing"), ImagingReason.NoSamples);
    }

    // --- [METADATA]

    [Theory]
    [InlineData(345, -20700f)]
    [InlineData(-210, 12600f)]
    public async Task CaptureMetadataTakesTheStandardAttributesAndReopensWhole(int offsetMinutes, float secondsToUtc) {
        FileMetadata written = FileMetadata.Empty with {
            Software = Some("Studio"),
            Created = Some(new DateTimeOffset(2031, 1, 2, 0, 15, 5, TimeSpan.FromMinutes(offsetMinutes))),
            Density = Some(143.5d),
            Fields = Map(("scene", "studio"), ("view", "Courtyard")),
        };
        string path = await fixtures.PathAsync("capture.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new PictureFile.Exr([new(None, PixelFrame.Row([Vector4.One], s_linear).ThrowIfFail(), ExrChannels.Rgba)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false)
            .Save(path, written).RunAsync(cancellation);

        ExrPartReport part = Assert.Single((await probe.ReadExrAsync(path, cancellation)).Parts);
        Assert.Equal(("2031:01:02 00:15:05", secondsToUtc, 143.5f, "Studio", "studio"),
            (part.Attributes["capDate"].GetString(), part.Attributes["utcOffset"].GetSingle(), part.Attributes["xDensity"].GetSingle(),
                part.Attributes["Software"].GetString(), part.Attributes["scene"].GetString()));
        FileMetadata read = await PictureFile.Metadata(path).RunAsync(cancellation);
        Assert.Equal(written, read);
        Assert.Equal(written.Zone, read.Zone);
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
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(new PictureFile.Exr([new(None, PixelFrame.Row([Vector4.One], s_linear).ThrowIfFail(), ExrChannels.Rgba)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false)
            .Write(FileMetadata.Empty with { Fields = Map((name, "studio")) }, sink), ImagingReason.Refused);
        Assert.Equal(0L, sink.Length);
    }
}
