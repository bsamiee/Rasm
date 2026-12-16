using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests;


[Collection<ImageProbeGroup>]
public sealed class ExrTests(ImageProbeFixture probe, Fixtures fixtures) {
    private static readonly FileMetadata s_metadata = new("Studio", DateTimeOffset.UnixEpoch, 72, Map(("scene", "studio")));

    private static PixelContent Colors { get; } = new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(Gamut.StandardRgb, new Transfer.Linear()));


    [Fact]
    public async Task CroppedExrStoresAssociatedHalfColorAndFullPrecisionDepth() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        Point origin = new(2, 1);
        PixelExtent size = PixelExtent.Validated(3, 2).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(7, 5).ThrowIfFail();
        float[] colors = [
            4f, 2f, -1f, 0.25f, 0.5f, 3f, 5f, 0f, 6f, -2f, 1f, 1f,
            2f, 1f, 0.25f, 0.5f, 3f, 6f, 2f, 1f, 8f, 10f, -4f, 0.125f,
        ];
        float[] distances = [
            1.0001f, 1.0001f, 1.0001f, 0.25f, 72719f, 72719f, 72719f, 0f, 4.25f, 4.25f, 4.25f, 1f,
            13.625f, 13.625f, 13.625f, 1f, 3.75f, 3.75f, 3.75f, 0.5f, 9.375f, 9.375f, 9.375f, 0.125f,
        ];
        PixelFrame beauty = new(origin, size, extent, Colors, block => colors.CopyTo(block));
        PixelFrame depth = new(origin, size, extent, new PixelContent.Values(), block => distances.CopyTo(block));
        ImageFile file = new ImageFile.Exr([new(None, beauty, ExrChannels.Rgba), new("depth", depth, ExrChannels.Z)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false);
        string path = Path.Combine(folder.FullName, "crop.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await file.Write(s_metadata, stream).RunAsync(cancellation);

        ExrReadReport report = await probe.ReadExrAsync(path, cancellation);
        ExrPartReport part = Assert.Single(report.Parts);
        Assert.Equal([2, 1], part.DataWindow[0]);
        Assert.Equal([4, 2], part.DataWindow[1]);
        Assert.Equal([0, 0], part.DisplayWindow[0]);
        Assert.Equal([6, 4], part.DisplayWindow[1]);
        Assert.Equal("lin_rec709_scene", part.Attributes["colorInteropID"].GetString());
        Assert.Equal("studio", part.Attributes["scene"].GetString());
        Assert.Equal("Studio", part.Attributes["Software"].GetString());
        Assert.Equal(["A", "B", "G", "R", "depth.Z"], [.. part.Channels.Keys.Order(StringComparer.Ordinal)]);
        AssertChannel(part.Channels["R"], "float16", [1d, 0d, 6d, 1d, 3d, 1d]);
        AssertChannel(part.Channels["G"], "float16", [0.5d, 0d, -2d, 0.5d, 6d, 1.25d]);
        AssertChannel(part.Channels["B"], "float16", [-0.25d, 0d, 1d, 0.125d, 2d, -0.5d]);
        AssertChannel(part.Channels["A"], "float16", [0.25d, 0d, 1d, 0.5d, 1d, 0.125d]);
        AssertChannel(part.Channels["depth.Z"], "float32", [1.0001f, 72719f, 4.25f, 13.625f, 3.75f, 9.375f]);
    }

    [Theory]
    [InlineData("none", true)]
    [InlineData("rle", true)]
    [InlineData("zips", true)]
    [InlineData("zip", true)]
    [InlineData("piz", true)]
    [InlineData("pxr24", true)]
    [InlineData("b44", false)]
    [InlineData("b44a", false)]
    [InlineData("htj2k256", true)]
    [InlineData("htj2k32", true)]
    public async Task AllTenExrCompressionsRoundTripThroughOpenExr(string key, bool lossless) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        ExrCompression compression = ExrCompression.Get(key);
        PixelExtent extent = PixelExtent.Validated(8, 4).ThrowIfFail();
        float[] samples = [.. Enumerable.Range(0, extent.Width * extent.Height).SelectMany(static i => new[] { i % 7 * 0.25f, i * 3 % 5 * 0.5f, (i + 2) % 4 * 0.25f, 1f })];
        PixelFrame frame = new(Point.Empty, extent, extent, Colors, block => samples.CopyTo(block));
        string path = Path.Combine(folder.FullName, $"{compression.Key}.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Exr([new(None, frame, ExrChannels.Rgba)], OutputDepth.Float16, compression, Multipart: false).Write(s_metadata, stream).RunAsync(cancellation);

        ExrReadReport report = await probe.ReadExrAsync(path, cancellation);
        ExrPartReport part = Assert.Single(report.Parts);
        PixelFrame read = await ImageFile.Read(path).RunAsync(cancellation);
        Assert.Equal(extent, read.Extent);
        ImmutableArray<double>[] channels = [part.Channels["R"].Values, part.Channels["G"].Values, part.Channels["B"].Values, part.Channels["A"].Values];
        Assert.All(Enumerable.Range(0, extent.Width * extent.Height * 4), offset => Assert.Equal((float)channels[offset % 4][offset / 4], read.Block[offset], 1e-5f));
        if (lossless)
            Assert.All(samples, (sample, offset) => Assert.Equal(sample, read.Block[offset], 1e-3f));
    }

    [Theory]
    [InlineData("coords")]
    [InlineData(null)]
    public async Task MultipartExrWritesIndependentWindowsAndReadsNamedOrUnnamedData(string? name) {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PixelExtent extent = PixelExtent.Validated(4, 3).ThrowIfFail();
        PixelExtent beautySize = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelExtent depthSize = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelFrame beauty = new(new Point(1, 0), beautySize, extent, Colors, static block => ((float[])[0.5f, 0.25f, 0.125f, 1f, 0.25f, 0.5f, 0.75f, 0.5f, 1f, 0f, 0.5f, 1f, 0f, 1f, 0.25f, 1f]).CopyTo(block));
        PixelFrame data = new(new Point(0, 2), depthSize, extent, new PixelContent.Values(), static block => ((float[])[0.25f, 0.5f, 0.75f, 0.5f, 1f, 2f, 3f, 0.25f]).CopyTo(block));
        Option<string> requested = Optional(name);
        Seq<ExrLayer<PixelFrame>> layers = [.. requested.Map(_ => new ExrLayer<PixelFrame>("beauty", beauty, ExrChannels.Rgba)).ToSeq(), new(requested, data, ExrChannels.Rgba)];
        string path = Path.Combine(folder.FullName, "multi.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Exr(
                layers,
                OutputDepth.Float32, ExrCompression.Pxr24, Multipart: true)
                .Write(s_metadata, stream).RunAsync(cancellation);

        ExrReadReport report = await probe.ReadExrAsync(path, cancellation);
        Assert.Equal(layers.Count, report.Parts.Length);
        Seq<string> names = await ImageFile.Layers(path).RunAsync(cancellation);
        Assert.Equal<string>(report.Parts.Select(static part => part.Name!).Distinct(StringComparer.Ordinal), names);
        ExrPartReport dataPart = report.Parts[^1];
        Assert.False(string.IsNullOrEmpty(dataPart.Name));
        requested.Iter(expected => Assert.Equal(expected, dataPart.Name));
        Assert.All(report.Parts[..^1], static color => {
            Assert.Equal("beauty", color.Name);
            Assert.Equal("lin_rec709_scene", color.Attributes["colorInteropID"].GetString());
            Assert.Equal([1, 0], color.DataWindow[0]);
            Assert.Equal([2, 1], color.DataWindow[1]);
        });
        Assert.Equal("data", dataPart.Attributes["colorInteropID"].GetString());
        Assert.Equal([0, 2], dataPart.DataWindow[0]);
        Assert.Equal([1, 2], dataPart.DataWindow[1]);

        PixelFrame readData = await ImageFile.Read(path, requested).RunAsync(cancellation);
        Assert.Equal(new Rectangle(0, 2, 2, 1), readData.Window);
        Assert.Equal(new PixelContent.Values(), readData.Content);
        Assert.Equal(new Vector4(0.25f, 0.5f, 0.75f, 0.5f), readData.View.Span[0, 0]);
        Assert.Equal(new Vector4(1f, 2f, 3f, 0.25f), readData.View.Span[0, 1]);
    }


    [Fact]
    public async Task NamedExrLayerKeepsItsDataWindowAndEmissivePixels() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string path = Path.Combine(folder.FullName, "offset.exr");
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
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string path = Path.Combine(folder.FullName, "torn.exr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ExrWriteChannel sample = new("float32", 1, 2, [1d, 2d]);
        ImmutableDictionary<string, ExrWriteChannel> channels = new[] { "ink.R", "ink.G", "ink.B", "paper.R", "paper.G", "paper.B" }
            .ToImmutableDictionary(static key => key, _ => sample, StringComparer.Ordinal);
        await probe.WriteExrAsync(path, ImmutableDictionary<string, object>.Empty, channels, cancellation);
        await using (FileStream file = File.OpenWrite(path))
            file.SetLength(file.Length - 2);

        Assert.Equal<string>(["ink", "paper"], (await ImageFile.Layers(path).RunAsync(cancellation)).Order(StringComparer.Ordinal));
    }


    [Fact]
    public async Task ExrRejectsIntegerDepthEmptyLayersMismatchedExtentsAndMissingNamedLayer() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        PixelExtent small = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelExtent large = PixelExtent.Validated(3, 2).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, small, small, Colors, static block => block.Fill(1f));
        PixelFrame other = new(Point.Empty, large, large, Colors, static block => block.Fill(1f));
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(new ImageFile.Exr([new(None, frame, ExrChannels.Rgba)], OutputDepth.UInt16, ExrCompression.Zip, Multipart: false).Write(s_metadata, sink), ImagingReason.Unsupported);
        _ = await Expect.FailReasonAsync(new ImageFile.Exr([], OutputDepth.Float16, ExrCompression.Zip, Multipart: false).Write(s_metadata, sink), ImagingReason.NoSamples);
        _ = await Expect.FailReasonAsync(new ImageFile.Exr([new("a", frame, ExrChannels.Rgba), new("b", other, ExrChannels.Rgba)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false).Write(s_metadata, sink), ImagingReason.Mismatch);

        string path = Path.Combine(folder.FullName, "single.exr");
        await using (FileStream stream = File.Create(path))
            await new ImageFile.Exr([new(None, frame, ExrChannels.Rgba)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false).Write(s_metadata, stream).RunAsync(TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(ImageFile.Read(path, "nonexistent"), ImagingReason.NoSamples);
    }


    private static void AssertChannel(ExrChannelReport actual, string dtype, double[] expected) {
        Assert.Equal(dtype, actual.Dtype);
        Assert.Equal(expected.Length, actual.Values.Length);
        Assert.All(expected, (value, index) => Assert.Equal(value, actual.Values[index], 1e-6d));
    }
}
