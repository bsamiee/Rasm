using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using CsCheck;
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
    private static readonly PixelContent.Colors s_linear = new(AlphaConvention.Straight, ColorEncoding.Linear(Gamut.StandardRgb));
    private static readonly PixelFrame s_white = PixelFrame.Row([Vector4.One], s_srgb).ThrowIfFail();
    private static readonly PixelFrame s_light = PixelFrame.Row([new(2f, 0.5f, -0.25f, 1f)], s_linear).ThrowIfFail();
    private static readonly PixelFrame s_displayP3 = PixelFrame.Row([new(0.75f, 0.25f, 0.5f, 1f)],
        new PixelContent.Colors(AlphaConvention.Straight, new ColorEncoding(Gamut.DisplayP3, Transfer.Gamma.Srgb))).ThrowIfFail();
    private static readonly PixelFrame s_scene = new(new Point(1, 0), PixelExtent.Validated(1, 1).ThrowIfFail(), PixelExtent.Validated(2, 1).ThrowIfFail(),
        new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.Linear(Gamut.Rec2020)), PixelSamples.Fill(1, 1, new Vector4(4f, 0.5f, 0.25f, 0.5f)));
    private static readonly PixelFrame s_beside = new(Point.Empty, s_scene.Size, s_scene.Extent, new PixelContent.Values(), PixelSamples.Fill(1, 1, Vector4.One));
    private static readonly ExrLayer<PixelStream> s_beauty = new(None, s_light, ExrChannels.Rgba);

    // --- [REFUSALS]

    private static ImageFile.Exr Exr(OutputDepth depth, params Seq<ExrLayer<PixelStream>> layers) => new(layers, depth, ExrCompression.Zip, Multipart: false);

    private static FileMetadata Field(string key, string value) => FileMetadata.Empty with { Fields = Map((key, value)) };

    public static TheoryData<ImageFile, FileMetadata, ImagingReason> Unwritable => new() {
        { Exr(OutputDepth.Float16), FileMetadata.Empty, ImagingReason.NoSamples },
        { Exr(OutputDepth.UInt16, s_beauty), FileMetadata.Empty, ImagingReason.Unsupported },
        { Exr(OutputDepth.Float16, new(None, s_scene, ExrChannels.Rgba), new("depth", s_beside, ExrChannels.Z)), FileMetadata.Empty, ImagingReason.Mismatch },
        { Exr(OutputDepth.Float16, s_beauty), Field("utcOffset", "studio"), ImagingReason.Refused },
        { Exr(OutputDepth.Float16, s_beauty), Field("chunkCount", "studio"), ImagingReason.Refused },
        { new ImageFile.Tiff(s_white, OutputDepth.UInt8, Alpha: false), Field("Caption", "first\nsecond"), ImagingReason.Malformed },
        { new ImageFile.Dng(s_light, "Camera", Some(float.PositiveInfinity), None, None), FileMetadata.Empty, ImagingReason.Range },
        { new ImageFile.Dng(s_light, "Camera", None, Some(UnitsNet.Length.FromMillimeters(-1d)), None), FileMetadata.Empty, ImagingReason.Range },
        { new ImageFile.Dng(s_light, "Camera", None, None, Some(-2f)), FileMetadata.Empty, ImagingReason.Range },
        { new ImageFile.Targa(s_displayP3, Alpha: false, RunLength: true), FileMetadata.Empty, ImagingReason.Unsupported },
        { new ImageFile.Jpeg(s_displayP3, JpegCodec.Validated(95, JpegColor.Cmyk).ThrowIfFail()), FileMetadata.Empty, ImagingReason.Unsupported },
    };

    [Theory]
    [MemberData(nameof(Unwritable), DisableDiscoveryEnumeration = true)]
    public async Task AFileThatCannotHoldItsPictureOrFieldsIsRefusedBeforeItsFirstByte(ImageFile file, FileMetadata metadata, ImagingReason reason) {
        await using MemoryStream sink = new();

        _ = await Expect.FailReasonAsync(file.Write(metadata, sink), reason);
        Assert.Equal(0L, sink.Length);
    }

    [Fact]
    public async Task SavingRefusesANameOfNoFormatAndADepthTheFormatCannotStore() {
        string unnamed = await fixtures.PathAsync("view.picture");
        string shallow = await fixtures.PathAsync("view.exr");

        _ = await Expect.FailReasonAsync(s_white.Save(unnamed, OutputDepth.UInt8), ImagingReason.UnknownFormat);
        _ = await Expect.FailReasonAsync(s_white.Save(shallow, OutputDepth.UInt8), ImagingReason.Unsupported);
        Assert.False(File.Exists(unnamed) || File.Exists(shallow));
    }

    [Fact]
    public async Task BytesOfNoFormatGoByTheirNameInAFaultApartFromAMissingFile() {
        Assert.Equal("embedded", (await Expect.FailReasonAsync(ImageFile.Read(new ImageLocation("embedded", new byte[8])), ImagingReason.UnknownFormat)).Subject);
        _ = await Expect.FailReasonAsync(ImageFile.Read(await fixtures.PathAsync("absent.png")), ImagingReason.Unreadable);
    }

    public static TheoryData<ImageFile, ImageFacts> Losses => new() {
        { Exr(OutputDepth.Float16, new ExrLayer<PixelStream>(None, s_scene, ExrChannels.Rgba)), ImageFacts.None },
        { Exr(OutputDepth.Float16, new ExrLayer<PixelStream>(None, s_scene, ExrChannels.Rgb)), ImageFacts.Alpha },
        { new ImageFile.Tiff(s_scene, OutputDepth.UInt16, Alpha: false), ImageFacts.Window | ImageFacts.Alpha | ImageFacts.Unbounded },
        { new ImageFile.Radiance(s_scene), ImageFacts.Window | ImageFacts.Alpha | ImageFacts.Density },
    };

    [Theory]
    [MemberData(nameof(Losses), DisableDiscoveryEnumeration = true)]
    public void AFileNamesWhatItWouldLoseBeforeItIsWritten(ImageFile file, ImageFacts expected)
        => Assert.Equal(expected, file.Losses(FileMetadata.Empty with { Software = Some("Studio"), Density = Some(300d) }));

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

    // --- [PNG]

    [Theory]
    [InlineData("uint8", 255d)]
    [InlineData("uint16", 65535d)]
    public async Task PngKeepsCroppedStraightSamplesAndClearsPixelsOutsideTheWindow(string depth, double full) {
        Vector4[] samples = [new(1f, 0f, 0.5f, 0f), new(0f, 0.5f, 1f, 0.25f), new(0.5f, 1f, 0f, 0.75f), new(0.25f, 0f, 1f, 1f)];
        PixelFrame frame = new(new Point(2, 1), PixelExtent.Validated(2, 2).ThrowIfFail(), PixelExtent.Validated(5, 4).ThrowIfFail(), s_srgb, PixelSamples.Fill(samples));
        string path = await fixtures.PathAsync("crop.png");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Png(frame, OutputDepth.Get(depth), Alpha: true).Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ImageReport reopened = await probe.ReadImageAsync(path, unassociatedAlpha: true, cancellation);
        Assert.Equal((5, 4, depth), (reopened.Width, reopened.Height, reopened.Dtype));
        Assert.Equal(["R", "G", "B", "A"], reopened.ChannelNames);
        Assert.Equal(PixelSamples.Create(5, 4, at => (at.X, at.Y) is (2 or 3, 1 or 2) ? samples[2 * at.Y + at.X - 4] : Vector4.Zero)
            .SelectMany(static pixel => new double[] { pixel.X, pixel.Y, pixel.Z, pixel.W }).Select(share => double.Round(share * full, MidpointRounding.ToEven)), reopened.Pixels);
    }

    [Fact]
    public async Task RemovingPngAlphaFlattensOverBlackInLinearLight() {
        PixelFrame frame = PixelFrame.Row([new(1f, 1f, 1f, 0f), new(1f, 1f, 1f, 0.5f)], s_srgb).ThrowIfFail();
        string path = await fixtures.PathAsync("flat.png");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Png(frame, OutputDepth.UInt16, Alpha: false).Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ImageReport reopened = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        float gray = (float)double.Round(ushort.MaxValue * (1.055d * double.Pow(0.5d, 1d / 2.4d) - 0.055d), MidpointRounding.ToEven);
        Expect.Close([0f, 0f, 0f, gray, gray, gray], [.. reopened.Pixels.Select(static sample => (float)sample)], 1f);
    }

    [Fact]
    public async Task PngPreservesRowsAcrossCompressedBands() {
        PixelExtent extent = PixelExtent.Validated(131, 1031).ThrowIfFail();
        Vector4[] samples = PixelSamples.Create(extent.Width, extent.Height,
            static at => new(at.X / 256f, at.Y / 2048f, (at.X + 3 * at.Y) % 17 / 32f, 1f));
        string path = await fixtures.PathAsync("bands.png");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Png(new PixelFrame(Point.Empty, extent, extent, s_srgb, PixelSamples.Fill(samples)), OutputDepth.UInt16, Alpha: true)
            .Save(path, FileMetadata.Empty).RunAsync(cancellation);

        ImageReport reopened = await probe.ReadImageAsync(path, unassociatedAlpha: true, cancellation);
        Expect.Close([.. MemoryMarshal.Cast<Vector4, float>(samples.AsSpan()).ToArray().Select(static sample => sample * ushort.MaxValue)],
            [.. reopened.Pixels.Select(static sample => (float)sample)], 1f);
    }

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

    [Fact]
    public async Task PngFieldsOfAnyLanguageReachOtherProgramsUnderTheLongestKeyword() {
        string longest = new('K', 79);
        FileMetadata metadata = FileMetadata.Empty with { Fields = Map(("Caption", "North: winter"), (longest, "برف\nStudio\U0001f3d4")) };
        string path = await fixtures.PathAsync("metadata.png");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Png(s_white, OutputDepth.UInt8, Alpha: false).Save(path, metadata).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal(("North: winter", "برف\nStudio\U0001f3d4"), (report.Attributes["Caption"].GetString(), report.Attributes[longest].GetString()));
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
        { new string('K', 80), "West" },
        { "Caption", "North\0West" },
        { "Caption", "North\ud800West" },
    };

    [Theory]
    [MemberData(nameof(UnrepresentablePngText), DisableDiscoveryEnumeration = true)]
    public async Task PngTextOutsideTheStandardIsRefusedByItsKeywordBeforeWriting(string key, string value) {
        await using MemoryStream sink = new();

        Assert.Equal(key, (await Expect.FailReasonAsync(new ImageFile.Png(s_white, OutputDepth.UInt8, Alpha: false)
            .Write(FileMetadata.Empty with { Fields = Map(("Author", "Studio"), (key, value)) }, sink), ImagingReason.Malformed)).Subject);
        Assert.Equal(0L, sink.Length);
    }

    // --- [JPEG]

    public static TheoryData<JpegColor, int[], int?> JpegComponents { get; } = new() {
        { JpegColor.Luminance, [1, 1], null },
        { JpegColor.Ratio444, [1, 1, 1, 1, 1, 1], null },
        { JpegColor.Ratio422, [2, 1, 1, 1, 1, 1], null },
        { JpegColor.Ratio420, [2, 2, 1, 1, 1, 1], null },
        { JpegColor.Ratio411, [4, 1, 1, 1, 1, 1], null },
        { JpegColor.Ratio410, [4, 2, 1, 1, 1, 1], null },
        { JpegColor.Cmyk, [1, 1, 1, 1, 1, 1, 1, 1], 0 },
        { JpegColor.Ycck, [1, 1, 1, 1, 1, 1, 1, 1], 2 },
    };

    [Theory]
    [MemberData(nameof(JpegComponents), DisableDiscoveryEnumeration = true)]
    public async Task JpegStoresTheSamplingAndColorOfItsComponentsAsAsked(JpegColor color, int[] factors, int? marker) {
        PixelExtent extent = PixelExtent.Validated(33, 17).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, s_srgb,
            PixelSamples.Fill(extent.Width, extent.Height, static at => new(at.X / 32f, 0.5f, at.Y / 16f, 1f)));
        string path = await fixtures.PathAsync("components.jpg");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Jpeg(frame, JpegCodec.Validated(95, color).ThrowIfFail()).Save(path, FileMetadata.Empty).RunAsync(cancellation);

        JpegHeaderReport report = await probe.ReadJpegHeaderAsync(path, cancellation);
        Assert.Equal(factors, report.Factors);
        Assert.Equal(marker, report.AdobeTransform);
    }

    [Theory]
    [InlineData(false, 128d, 255d)]
    [InlineData(true, 225d, 234d)]
    public async Task AJpegWithAGainMapShowsItsStandardPictureAndReopensInItsOwnLight(bool stated, double low, double high) {
        PixelExtent extent = PixelExtent.Validated(64, 32).ThrowIfFail();
        PixelFrame Halves(ColorEncoding encoding, float left, float right) => new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Opaque, encoding),
            PixelSamples.Fill(extent.Width, extent.Height, at => new(new Vector3(at.X < 32 ? left : right), 1f)));
        string path = await fixtures.PathAsync("window.jpg");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.GainMap(Halves(ColorEncoding.Linear(Gamut.StandardRgb), 0.25f, 4f), ImageFormat.Jpeg, 100) {
            Standard = stated ? Some<PixelStream>(Halves(ColorEncoding.Srgb, 0.4f, 0.9f)) : None,
        }.Save(path, FileMetadata.Empty).RunAsync(cancellation);

        PixelFrame reopened = await ImageFile.Read(path).RunAsync(cancellation);
        Assert.Equal(Some(ColorEncoding.Linear(Gamut.StandardRgb)), reopened.Content.Encoding);
        Expect.Close([0.25f, 4f], [reopened.View.Span[16, 8].X, reopened.View.Span[16, 56].X], 0.25f);
        Assert.InRange((await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation)).Pixels[3 * ((16 * extent.Width) + 56)], low, high);
    }

    // --- [ROWS]

    [Fact]
    public async Task RadianceKeepsLightAboveWhiteAcrossRunsAndRows() {
        PixelExtent extent = PixelExtent.Validated(140, 3).ThrowIfFail();
        Vector4[] samples = PixelSamples.Create(extent.Width, extent.Height, static at => at.X < 130 ? new(96f * (at.Y + 1), 0.5f, 0.0625f, 1f) : new(at.X / 128f, at.Y, 0f, 1f));
        PixelFrame frame = new(Point.Empty, extent, extent, new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.Linear(Gamut.StandardRgb)), PixelSamples.Fill(samples));
        string path = await fixtures.PathAsync("light.hdr");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await new ImageFile.Radiance(frame).Save(path, FileMetadata.Empty with { Software = Some("Studio") }).RunAsync(cancellation);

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

    public static TheoryData<string, Func<PixelFrame, ImageFile>> PackedRasters { get; } = new() {
        { "rows.bmp", static frame => new ImageFile.Bmp(frame, Alpha: false) },
        { "rows.tga", static frame => new ImageFile.Targa(frame, Alpha: false, RunLength: false) },
        { "runs.tga", static frame => new ImageFile.Targa(frame, Alpha: false, RunLength: true) },
    };

    [Theory]
    [MemberData(nameof(PackedRasters), DisableDiscoveryEnumeration = true)]
    public async Task PackedRasterKeepsTopAndBottomRowsInOrderAcrossPaddingAndRunBoundaries(string fileName, Func<PixelFrame, ImageFile> file) {
        PixelExtent extent = PixelExtent.Validated(131, 2).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, s_srgb,
            PixelSamples.Fill(extent.Width, extent.Height, static at => new((at.Y is 0 ? new Vector3(197f, 65f, 11f) : new Vector3(13f, 71f, 223f)) / 255f, 1f)));
        string path = await fixtures.PathAsync(fileName);
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await file(frame).Save(path, FileMetadata.Empty).RunAsync(cancellation);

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
    public void AFieldIsDescribedExactlyWhereItsLineReadsBackWhole() {
        Gen<char[]> text = Gen.Char["ab: \0\r\n\f\u0085\u2028\u2029"].Array[0, 3];
        text.Select(text).Sample(static field => {
            string key = new(field.Item1);
            string value = new(field.Item2);
            string line = $"{key}: {value}";
            bool whole = !line.Contains('\0', StringComparison.Ordinal) && FileMetadata.Fielded(line).AsEnumerable().SequenceEqual([(key, value)]);

            Assert.Equal(whole ? Some(line) : None, Field(key, value).Description.ToOption().Flatten());
        });
    }

    [Fact]
    public void AStampIsATimeExactlyWhereItsZoneAndInstantExist() {
        Assert.All(
            from stamp in new[] { "0001:01:01 00:00:00", "2024:02:29 13:45:10", "9999:12:31 23:30:00" }
            from minutes in new[] { -841, -840, -60, 0, 60, 840, 841 }
            from seconds in new[] { 0, 30 }
            select (Stamp: stamp, Offset: TimeSpan.FromSeconds(60 * minutes + seconds)),
            static row => {
                DateTime local = DateTime.ParseExact(row.Stamp, "yyyy:MM:dd HH:mm:ss", CultureInfo.InvariantCulture);
                Assert.Equal(Try.lift(() => new DateTimeOffset(local, row.Offset)).Run().ToOption().Map(static held => (held.DateTime, held.Offset)),
                    FileMetadata.Stamped(row.Stamp, row.Offset).Map(static held => (held.DateTime, held.Offset)));
            });
        Assert.True(FileMetadata.Stamped("2023:02:29 13:45:10", TimeSpan.Zero).IsNone);
    }
}
