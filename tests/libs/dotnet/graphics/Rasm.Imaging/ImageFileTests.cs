using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<ImageProbeGroup>]
public sealed class ImageFileTests(ImageProbeFixture probe, Fixtures fixtures) {
    private static readonly PixelContent.Colors s_srgb = new(AlphaConvention.Straight, ColorEncoding.Srgb);

    // --- [COLOR]

    [Fact]
    public async Task ExternalColorMetadataDeterminesTheEncodingOfDecodedSamples() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ImmutableArray<SampleReport> samples = await probe.WriteSamplesAsync(folder.FullName, cancellation);

        await Assert.AllAsync(samples, async sample => {
            PixelFrame decoded = await ImageFile.Read(Path.Combine(folder.FullName, sample.Name)).RunAsync(cancellation);
            ColorEncoding encoding = new(Gamut.Parse(sample.Gamut, CultureInfo.InvariantCulture), Transfer.Read(sample.Transfer).ThrowIfFail());

            AlphaConvention alpha = sample.Alpha switch {
                nameof(AlphaConvention.Associated) => AlphaConvention.Associated,
                nameof(AlphaConvention.Straight) => AlphaConvention.Straight,
                nameof(AlphaConvention.Opaque) => AlphaConvention.Opaque,
                _ => throw new InvalidDataException(sample.Alpha),
            };
            Assert.Equal(new PixelContent.Colors(alpha, encoding), decoded.Content);
            Expect.Close([.. sample.Pixels.Select(static pixel => new Vector4(pixel.AsSpan()))], MemoryMarshal.Cast<float, Vector4>(decoded.Block), sample.Tolerance);
        });
    }

    public static TheoryData<RasterCodec> UntaggedColorCodecs { get; } = new() {
        { new RasterCodec.Targa(RunLength: true) },
        { RasterCodec.Jpeg.Validated(95, JpegColor.Cmyk).ThrowIfFail() },
        { RasterCodec.Jpeg.Validated(95, JpegColor.Ycck).ThrowIfFail() },
    };

    [Theory]
    [MemberData(nameof(UntaggedColorCodecs), DisableDiscoveryEnumeration = true)]
    public async Task UntaggedRasterCodecsRefuseToDiscardWideGamutColorInterpretation(RasterCodec codec) {
        PixelContent.Colors p3 = new(AlphaConvention.Straight, new ColorEncoding(Gamut.DisplayP3, Transfer.Gamma.Srgb));
        PixelFrame frame = PixelFrame.Row([new(0.75f, 0.25f, 0.5f, 1f)], p3).ThrowIfFail();
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(new ImageFile.Raster(frame, Alpha: false, codec).Write(FileMetadata.Empty, sink), ImagingReason.Unsupported);
        Assert.Equal(0L, sink.Length);
    }

    // --- [PNG]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task PngKeepsCroppedStraightSamplesAndClearsPixelsOutsideTheWindow(bool wide) {
        PixelExtent size = PixelExtent.Validated(2, 2).ThrowIfFail();
        PixelExtent canvas = PixelExtent.Validated(5, 4).ThrowIfFail();
        Vector4[] samples = [new(1f, 0f, 0.5f, 0f), new(0f, 0.5f, 1f, 0.25f), new(0.5f, 1f, 0f, 0.75f), new(0.25f, 0f, 1f, 1f)];
        PixelFrame frame = new(new Point(2, 1), size, canvas, s_srgb, PixelSamples.Fill(samples));
        string path = await fixtures.PathAsync("crop.png");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, Alpha: true, new RasterCodec.Png(wide)).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ImageReport reopened = await probe.ReadImageAsync(path, unassociatedAlpha: true, cancellation);
        double full = wide ? ushort.MaxValue : byte.MaxValue;
        double half = wide ? 32768d : 128d;
        double quarter = wide ? 16384d : 64d;
        double threeQuarters = wide ? 49151d : 191d;
        Assert.Equal((5, 4, wide ? "uint16" : "uint8"), (reopened.Width, reopened.Height, reopened.Dtype));
        Assert.Equal(["R", "G", "B", "A"], reopened.ChannelNames);
        Assert.Equal(new double[28].Concat([
            full, 0d, half, 0d, 0d, half, full, quarter,
            0d, 0d, 0d, 0d, 0d, 0d, 0d, 0d, 0d, 0d, 0d, 0d,
            half, full, 0d, threeQuarters, quarter, 0d, full, full,
        ]).Concat(new double[24]), reopened.Pixels);
    }

    [Fact]
    public async Task RemovingPngAlphaFlattensOverBlackInLinearLight() {
        PixelFrame frame = PixelFrame.Row([new(1f, 1f, 1f, 0f), new(1f, 1f, 1f, 0.5f)], s_srgb).ThrowIfFail();
        string path = await fixtures.PathAsync("flat.png");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, Alpha: false, new RasterCodec.Png(Wide: true)).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ImageReport reopened = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        double gray = double.Round(ushort.MaxValue * (1.055d * double.Pow(0.5d, 1d / 2.4d) - 0.055d), MidpointRounding.ToEven);
        Assert.Equal(["R", "G", "B"], reopened.ChannelNames);
        Expect.Close([0f, 0f, 0f, (float)gray, (float)gray, (float)gray], [.. reopened.Pixels.Select(static sample => (float)sample)], 1f);
    }

    [Fact]
    public async Task PngPreservesRowsAcrossCompressedBands() {
        PixelExtent extent = PixelExtent.Validated(131, 1031).ThrowIfFail();
        Vector4[] samples = PixelSamples.Create(extent.Width, extent.Height,
            static at => new(at.X / 256f, at.Y / 2048f, (at.X + 3 * at.Y) % 17 / 32f, 1f));
        PixelFrame frame = new(Point.Empty, extent, extent, s_srgb, PixelSamples.Fill(samples));
        string path = await fixtures.PathAsync("bands.png");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, Alpha: true, new RasterCodec.Png(Wide: true)).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ImageReport reopened = await probe.ReadImageAsync(path, unassociatedAlpha: true, cancellation);
        Expect.Close([.. MemoryMarshal.Cast<Vector4, float>(samples.AsSpan()).ToArray().Select(static sample => sample * ushort.MaxValue)],
            [.. reopened.Pixels.Select(static sample => (float)sample)], 1f);
    }

    [Fact]
    public async Task PngWritesUserFieldsAsReadableImageMetadata() {
        PixelFrame frame = PixelFrame.Row([Vector4.One], s_srgb).ThrowIfFail();
        string path = await fixtures.PathAsync("metadata.png");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        string longestKeyword = new('K', 79);
        FileMetadata metadata = FileMetadata.Empty with { Fields = Map(("Caption", "North: winter"), (longestKeyword, "برف\nStudio\U0001f3d4")) };

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, Alpha: false, new RasterCodec.Png(Wide: false))
                .Write(metadata, stream).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal("North: winter", report.Attributes["Caption"].GetString());
        Assert.Equal("برف\nStudio\U0001f3d4", report.Attributes[longestKeyword].GetString());
        Assert.Equal(metadata.Fields, (await ImageFile.Metadata(path).RunAsync(cancellation)).Fields);
    }

    public static TheoryData<string, string> UnrepresentablePngText { get; } = new() {
        { "", "West" },
        { " Caption", "West" },
        { "Caption ", "West" },
        { "North  view", "West" },
        { "North\u00a0view", "West" },
        { "North\u007fview", "West" },
        { "North\u0100view", "West" },
        { "North\0view", "West" },
        { new string('K', 80), "West" },
        { "Caption", "North\0West" },
        { "Caption", "North\ud800West" },
    };

    [Theory]
    [MemberData(nameof(UnrepresentablePngText), DisableDiscoveryEnumeration = true)]
    public async Task PngRejectsUnrepresentableTextFieldsBeforeWriting(string key, string value) {
        PixelFrame frame = PixelFrame.Row([Vector4.One], s_srgb).ThrowIfFail();
        await using MemoryStream sink = new();
        FileMetadata metadata = FileMetadata.Empty with { Fields = Map(("Author", "Studio"), (key, value)) };

        Fault<ImagingReason> fault = await Expect.FailReasonAsync(
            new ImageFile.Raster(frame, Alpha: false, new RasterCodec.Png(Wide: false)).Write(metadata, sink), ImagingReason.Malformed);
        Assert.Equal(key, Assert.IsType<string>(fault.Subject));
        Assert.Equal(0L, sink.Length);
    }

    // --- [JPEG]

    public static TheoryData<JpegColor, int, int> ChromaSampling { get; } = new() {
        { JpegColor.Ratio444, 1, 1 },
        { JpegColor.Ratio422, 2, 1 },
        { JpegColor.Ratio420, 2, 2 },
        { JpegColor.Ratio411, 4, 1 },
        { JpegColor.Ratio410, 4, 2 },
    };

    [Theory]
    [MemberData(nameof(ChromaSampling), DisableDiscoveryEnumeration = true)]
    public async Task JpegStoresTheRequestedHorizontalAndVerticalChromaSampling(JpegColor color, int x, int y) {
        PixelExtent extent = PixelExtent.Validated(33, 17).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, s_srgb,
            PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.X / 32f, 0.5f, at.Y / 16f, 1f)));
        string path = await fixtures.PathAsync("sampling.jpg");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        RasterCodec.Jpeg codec = RasterCodec.Jpeg.Validated(95, color).ThrowIfFail();

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, Alpha: false, codec).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        JpegHeaderReport report = await probe.ReadJpegHeaderAsync(path, cancellation);
        Assert.Equal(new[] { x, y, 1, 1, 1, 1 }, report.Factors);
    }

    public static TheoryData<JpegColor, int, int?> JpegComponents { get; } = new() {
        { JpegColor.Luminance, 1, null },
        { JpegColor.Cmyk, 4, 0 },
        { JpegColor.Ycck, 4, 2 },
    };

    [Theory]
    [MemberData(nameof(JpegComponents), DisableDiscoveryEnumeration = true)]
    public async Task JpegMarksHowItsEncodedComponentsRepresentColor(JpegColor color, int components, int? marker) {
        PixelFrame frame = PixelFrame.Row([new(0.75f, 0.25f, 0.5f, 1f)], s_srgb).ThrowIfFail();
        string path = await fixtures.PathAsync("components.jpg");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, Alpha: false, RasterCodec.Jpeg.Validated(95, color).ThrowIfFail()).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        JpegHeaderReport report = await probe.ReadJpegHeaderAsync(path, cancellation);
        Assert.Equal(components, report.Factors.Length / 2);
        Assert.Equal(marker, report.AdobeTransform);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(101)]
    public void JpegRefusesQualityOutsideTheEncoderRange(int quality) => Expect.FailedReason(RasterCodec.Jpeg.Validated(quality, JpegColor.Ratio444), ImagingReason.Range);

    // --- [FILES]

    public static TheoryData<RasterCodec, string> PackedRasters { get; } = new() {
        { new RasterCodec.Bmp(), "rows.bmp" },
        { new RasterCodec.Targa(RunLength: false), "rows.tga" },
        { new RasterCodec.Targa(RunLength: true), "runs.tga" },
    };

    [Theory]
    [MemberData(nameof(PackedRasters), DisableDiscoveryEnumeration = true)]
    public async Task PackedRasterKeepsTopAndBottomRowsInOrderAcrossPaddingAndRunBoundaries(RasterCodec codec, string fileName) {
        PixelExtent extent = PixelExtent.Validated(131, 2).ThrowIfFail();
        Vector4 top = new(197f / 255f, 65f / 255f, 11f / 255f, 1f);
        Vector4 bottom = new(13f / 255f, 71f / 255f, 223f / 255f, 1f);
        PixelFrame frame = new(Point.Empty, extent, extent, s_srgb,
            PixelSamples.Fill(extent.Width, extent.Height, at => at.Y is 0 ? top : bottom));
        string path = await fixtures.PathAsync(fileName);
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, Alpha: false, codec).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ImageReport reopened = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal((131, 2), (reopened.Width, reopened.Height));
        Assert.Equal(Enumerable.Repeat<double[]>([197d, 65d, 11d], extent.Width)
            .Concat(Enumerable.Repeat<double[]>([13d, 71d, 223d], extent.Width)).SelectMany(static row => row), reopened.Pixels);
    }

    [Fact]
    public async Task AnUnrecognizedFileHasADifferentFaultFromAMissingFile() {
        string bogus = await fixtures.PathAsync("bogus.bin");
        await File.WriteAllBytesAsync(bogus, [1, 2, 3, 4, 5, 6, 7, 8], TestContext.Current.CancellationToken);

        _ = await Expect.FailReasonAsync(ImageFile.Read(bogus), ImagingReason.UnknownFormat);
        _ = await Expect.FailReasonAsync(ImageFile.Read(Path.ChangeExtension(bogus, ".absent")), ImagingReason.Unreadable);
    }

    [Theory]
    [InlineData("0001:01:01 00:00:00", 0, "0001-01-01T00:00:00+00:00")]
    [InlineData("0001:01:01 00:00:00", -3_600, "0001-01-01T00:00:00-01:00")]
    [InlineData("2024:02:29 13:45:10", 50_400, "2024-02-29T13:45:10+14:00")]
    [InlineData("2024:02:29 13:45:10", -50_400, "2024-02-29T13:45:10-14:00")]
    public void AStampWithinTheRepresentableInstantsKeepsItsLocalTimeAndOffset(string stamp, int seconds, string expected) {
        Assert.True(DateTimeOffset.TryParse(expected, CultureInfo.InvariantCulture, out DateTimeOffset parsed));
        Assert.Equal(Some((parsed.DateTime, parsed.Offset)), FileMetadata.Stamped(stamp, TimeSpan.FromSeconds(seconds)).Map(static held => (held.DateTime, held.Offset)));
    }

    [Theory]
    [InlineData("0001:01:01 00:00:00", 3_600)]
    [InlineData("9999:12:31 23:30:00", -3_600)]
    [InlineData("2024:02:29 13:45:10", 50_460)]
    [InlineData("2024:02:29 13:45:10", -50_460)]
    [InlineData("2024:02:29 13:45:10", 30)]
    [InlineData("2023:02:29 13:45:10", 0)]
    public void AStampOutsideTheRepresentableInstantsOrZonesIsNotATime(string stamp, int seconds) => Assert.True(FileMetadata.Stamped(stamp, TimeSpan.FromSeconds(seconds)).IsNone);
}
