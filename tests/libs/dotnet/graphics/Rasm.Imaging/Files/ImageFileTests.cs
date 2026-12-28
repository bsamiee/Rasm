using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<ImageProbeGroup>]
public sealed class ImageFileTests(ImageProbeFixture probe, Fixtures fixtures) {
    private static readonly PixelContent.Colors s_srgb = new(AlphaConvention.Straight, ColorEncoding.Srgb);
    private static readonly PixelFrame s_scene = new(new Point(1, 0), PixelExtent.Validated(1, 1).ThrowIfFail(), PixelExtent.Validated(2, 1).ThrowIfFail(),
        new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(Gamut.Rec2020)), PixelSamples.Fill(1, 1, new Vector4(4f, 0.5f, 0.25f, 0.5f)));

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

    private static readonly PixelFrame s_displayP3 = PixelFrame.Row([new(0.75f, 0.25f, 0.5f, 1f)],
        new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(Gamut.DisplayP3, Transfer.Gamma.Srgb))).ThrowIfFail();

    public static TheoryData<ImageFile> UntaggedColorFiles { get; } = new() {
        { new ImageFile.Targa(s_displayP3, Alpha: false, RunLength: true) },
        { new ImageFile.Jpeg(s_displayP3, JpegCodec.Validated(95, JpegColor.Cmyk).ThrowIfFail()) },
        { new ImageFile.Jpeg(s_displayP3, JpegCodec.Validated(95, JpegColor.Ycck).ThrowIfFail()) },
    };

    [Theory]
    [MemberData(nameof(UntaggedColorFiles), DisableDiscoveryEnumeration = true)]
    public async Task FilesWithNoColorTagRefuseToDiscardWideGamutColorInterpretation(ImageFile file) {
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(file.Write(FileMetadata.Empty, sink), ImagingReason.Unsupported);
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
            await new ImageFile.Png(frame, wide ? OutputDepth.UInt16 : OutputDepth.UInt8, Alpha: true).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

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
            await new ImageFile.Png(frame, OutputDepth.UInt16, Alpha: false).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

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
            await new ImageFile.Png(frame, OutputDepth.UInt16, Alpha: true).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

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
            await new ImageFile.Png(frame, OutputDepth.UInt8, Alpha: false)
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
            new ImageFile.Png(frame, OutputDepth.UInt8, Alpha: false).Write(metadata, sink), ImagingReason.Malformed);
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
        JpegCodec codec = JpegCodec.Validated(95, color).ThrowIfFail();

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Jpeg(frame, codec).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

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
            await new ImageFile.Jpeg(frame, JpegCodec.Validated(95, color).ThrowIfFail()).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        JpegHeaderReport report = await probe.ReadJpegHeaderAsync(path, cancellation);
        Assert.Equal(components, report.Factors.Length / 2);
        Assert.Equal(marker, report.AdobeTransform);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(101)]
    public void JpegRefusesQualityOutsideTheEncoderRange(int quality) => Expect.FailedReason(JpegCodec.Validated(quality, JpegColor.Ratio444), ImagingReason.Range);

    // --- [GAIN_MAPS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AJpegWithAGainMapShowsItsStandardPictureAndReopensInItsOwnLight(bool stated) {
        PixelExtent extent = PixelExtent.Validated(64, 32).ThrowIfFail();
        PixelFrame light = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Linear(Gamut.StandardRgb)),
            PixelSamples.Fill(extent.Width, extent.Height, static at => at.X < 32 ? new(0.25f, 0.25f, 0.25f, 1f) : new(4f, 4f, 4f, 1f)));
        PixelFrame shown = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Srgb),
            PixelSamples.Fill(extent.Width, extent.Height, static at => at.X < 32 ? new(0.4f, 0.4f, 0.4f, 1f) : new(0.9f, 0.9f, 0.9f, 1f)));
        string path = await fixtures.PathAsync("window.jpg");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.GainMap(light, ImageFormat.Jpeg, 100) { Standard = stated ? Some<PixelStream>(shown) : None }.Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        PixelFrame reopened = await ImageFile.Read(path).RunAsync(cancellation);
        ImageReport standard = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal(Some(ColorEncoding.Linear(Gamut.StandardRgb)), reopened.Content.Encoding);
        Expect.Close([0.25f, 4f], [reopened.View.Span[16, 8].X, reopened.View.Span[16, 56].X], 0.25f);
        double bright = standard.Pixels[3 * ((16 * extent.Width) + 56)];
        Assert.InRange(bright, stated ? 225d : 128d, stated ? 234d : 255d);
    }

    // --- [DAMAGE]

    [Fact]
    public async Task APngCutShortGivesTheRowsItHolds() {
        PixelExtent extent = PixelExtent.Validated(64, 256).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, s_srgb, PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.X / 63f, at.Y / 255f, (at.Index * 37) % 256 / 255f, 1f)));
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await using MemoryStream stream = new();
        await new ImageFile.Png(frame, OutputDepth.UInt8, Alpha: false).Write(FileMetadata.Empty, stream).RunAsync(cancellation);
        ImageLocation cut = new("cut.png", stream.ToArray()[..(int)(stream.Length / 2)]);

        PixelFrame read = await ImageFile.Read(cut, partial: true).RunAsync(cancellation);

        Assert.False(read.Damage.IsEmpty);
        Expect.Close(frame.View.Span[..8, ..].ToArray().Cast<Vector4>().ToArray(), read.View.Span[..8, ..].ToArray().Cast<Vector4>().ToArray(), 1f / 255f);
        _ = await Expect.FailReasonAsync(ImageFile.Read(cut), ImagingReason.Damaged);
    }

    // --- [RADIANCE]

    [Fact]
    public async Task RadianceKeepsLightAboveWhiteAcrossRunsAndRows() {
        PixelExtent extent = PixelExtent.Validated(140, 3).ThrowIfFail();
        Vector4[] samples = PixelSamples.Create(extent.Width, extent.Height, static at => at.X < 130 ? new(96f * (at.Y + 1), 0.5f, 0.0625f, 1f) : new(at.X / 128f, at.Y, 0f, 1f));
        PixelFrame frame = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Linear(Gamut.StandardRgb)), PixelSamples.Fill(samples));
        string path = await fixtures.PathAsync("light.hdr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Radiance(frame).Write(FileMetadata.Empty with { Software = Some("Studio") }, stream).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal(("hdr", 140, 3), (report.Format, report.Width, report.Height));
        Assert.All(samples.Zip(report.Pixels.Chunk(3)), static pair => Near(pair.First, [.. pair.Second.Select(static lane => (float)lane)]));
        PixelFrame reopened = await ImageFile.Read(path).RunAsync(cancellation);
        Assert.All(samples.Zip(reopened.Block.ToArray().Chunk(4)), static pair => Near(pair.First, pair.Second.AsSpan(0, 3)));
        Assert.Equal(Some("Studio"), (await ImageFile.Metadata(path).RunAsync(cancellation)).Software);
        Rectangle region = new(127, 1, 9, 2);
        Assert.Equal(reopened.Cut(region).ThrowIfFail().Block.ToArray(), (await ImageFile.Read(path, region: region).RunAsync(cancellation)).Block.ToArray());

        static void Near(Vector4 light, ReadOnlySpan<float> actual)
            => Expect.Close([light.X, light.Y, light.Z], actual, float.Max(light.X, float.Max(light.Y, light.Z)) / 128f);
    }

    // --- [METADATA]

    [Fact]
    public async Task DensityAndAnUnzonedCaptureTimeSurviveInAFileWithoutAZone() {
        string path = await fixtures.PathAsync("camera.png");
        using (SixLabors.ImageSharp.Image<SixLabors.ImageSharp.PixelFormats.Rgba32> image = new(1, 1)) {
            image.Metadata.ResolutionUnits = SixLabors.ImageSharp.Metadata.PixelResolutionUnit.PixelsPerMeter;
            (image.Metadata.HorizontalResolution, image.Metadata.VerticalResolution) = (10_000d, 10_000d);
            image.Metadata.ExifProfile = new();
            image.Metadata.ExifProfile.SetValue(SixLabors.ImageSharp.Metadata.Profiles.Exif.ExifTag.DateTimeOriginal, "2031:01:02 00:15:05");
            await SixLabors.ImageSharp.ImageExtensions.SaveAsPngAsync(image, path, TestContext.Current.CancellationToken);
        }

        FileMetadata metadata = await ImageFile.Metadata(path).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(254d, metadata.Density.IfNone(0d), 1e-6);
        Assert.True(metadata.Created.IsNone);
        Assert.Equal(Some("2031:01:02 00:15:05"), metadata.Fields.Find("DateTimeOriginal"));
    }

    [Fact]
    public async Task APictureHeldInMemoryReadsAsTheFileItCameFrom() {
        PixelFrame frame = PixelFrame.Row([new(1f, 0f, 0f, 1f), new(0f, 0f, 1f, 1f)], s_srgb).ThrowIfFail();
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await using MemoryStream stream = new();
        await new ImageFile.Png(frame, OutputDepth.UInt8, Alpha: false).Write(FileMetadata.Empty with { Fields = Map(("lanes", "roughness")) }, stream).RunAsync(cancellation);

        PixelFrame read = await ImageFile.Read(new ImageLocation("embedded", stream.ToArray())).RunAsync(cancellation);

        Assert.Equal([1f, 0f, 0f, 1f, 0f, 0f, 1f, 1f], read.Block.ToArray());
        Assert.Equal(Some("roughness"), (await ImageFile.Metadata(new ImageLocation("embedded", stream.ToArray())).RunAsync(cancellation)).Fields.Find("lanes"));
        Assert.Equal("embedded", (await Expect.FailReasonAsync(ImageFile.Read(new ImageLocation("embedded", new byte[8])), ImagingReason.UnknownFormat)).Subject);
    }

    // --- [FILES]

    public static TheoryData<string, Func<PixelFrame, ImageFile>> PackedRasters { get; } = new() {
        { "rows.bmp", static frame => new ImageFile.Bmp(frame, Alpha: false) },
        { "rows.tga", static frame => new ImageFile.Targa(frame, Alpha: false, RunLength: false) },
        { "runs.tga", static frame => new ImageFile.Targa(frame, Alpha: false, RunLength: true) },
    };

    [Theory]
    [MemberData(nameof(PackedRasters), DisableDiscoveryEnumeration = true)]
    public async Task PackedRasterKeepsTopAndBottomRowsInOrderAcrossPaddingAndRunBoundaries(string fileName, Func<PixelFrame, ImageFile> file) {
        PixelExtent extent = PixelExtent.Validated(131, 2).ThrowIfFail();
        Vector4 top = new(197f / 255f, 65f / 255f, 11f / 255f, 1f);
        Vector4 bottom = new(13f / 255f, 71f / 255f, 223f / 255f, 1f);
        PixelFrame frame = new(Point.Empty, extent, extent, s_srgb,
            PixelSamples.Fill(extent.Width, extent.Height, at => at.Y is 0 ? top : bottom));
        string path = await fixtures.PathAsync(fileName);
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await file(frame).Write(FileMetadata.Empty, stream).RunAsync(cancellation);

        ImageReport reopened = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal((131, 2), (reopened.Width, reopened.Height));
        Assert.Equal(Enumerable.Repeat<double[]>([197d, 65d, 11d], extent.Width)
            .Concat(Enumerable.Repeat<double[]>([13d, 71d, 223d], extent.Width)).SelectMany(static row => row), reopened.Pixels);
    }

    [Theory]
    [InlineData("view.exr", "float16", 1d)]
    [InlineData("view.TIFF", "uint16", 65535d)]
    [InlineData("view.png", "uint8", 255d)]
    public async Task SavingAFrameTakesTheFormatFromTheFileName(string fileName, string depth, double white) {
        PixelFrame frame = PixelFrame.Row([new(1f, 0f, 1f, 1f), new(0f, 1f, 0f, 1f)],
            new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Linear(Gamut.StandardRgb))).ThrowIfFail();
        string path = await fixtures.PathAsync(fileName);
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await frame.Save(path, OutputDepth.Get(depth)).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: true, cancellation);
        Assert.Equal((2, 1, depth), (report.Width, report.Height, report.Dtype));
        Assert.Equal([white, 0d, white, 0d, white, 0d], report.Pixels);
    }

    [Fact]
    public async Task SavingRefusesANameOfNoFormatAndADepthTheFormatCannotStore() {
        PixelFrame frame = PixelFrame.Row([Vector4.One], s_srgb).ThrowIfFail();
        string unnamed = await fixtures.PathAsync("view.picture");
        string shallow = await fixtures.PathAsync("view.exr");

        _ = await Expect.FailReasonAsync(frame.Save(unnamed, OutputDepth.UInt8), ImagingReason.UnknownFormat);
        _ = await Expect.FailReasonAsync(frame.Save(shallow, OutputDepth.UInt8), ImagingReason.Unsupported);
        Assert.False(File.Exists(unnamed) || File.Exists(shallow));
    }

    public static TheoryData<ImageFile, ImageFacts> Losses { get; } = new() {
        { new ImageFile.Exr([new(None, s_scene, ExrChannels.Rgba)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false), ImageFacts.None },
        { new ImageFile.Exr([new(None, s_scene, ExrChannels.Rgb)], OutputDepth.Float16, ExrCompression.Zip, Multipart: false), ImageFacts.Alpha },
        { new ImageFile.Tiff(s_scene, OutputDepth.Float32, Alpha: true), ImageFacts.Window },
        { new ImageFile.Tiff(s_scene, OutputDepth.UInt16, Alpha: false), ImageFacts.Window | ImageFacts.Alpha | ImageFacts.Unbounded },
        { new ImageFile.Png(s_scene, OutputDepth.UInt16, Alpha: true), ImageFacts.Window | ImageFacts.Unbounded },
        { new ImageFile.Radiance(s_scene), ImageFacts.Window | ImageFacts.Alpha | ImageFacts.Density },
        { new ImageFile.Targa(s_scene, Alpha: true, RunLength: false),
            ImageFacts.Window | ImageFacts.Unbounded | ImageFacts.Color | ImageFacts.Density | ImageFacts.Software },
    };

    [Theory]
    [MemberData(nameof(Losses), DisableDiscoveryEnumeration = true)]
    public void AFileNamesWhatItWouldLoseBeforeItIsWritten(ImageFile file, ImageFacts expected)
        => Assert.Equal(expected, file.Losses(FileMetadata.Empty with { Software = Some("Studio"), Density = Some(300d) }));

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
