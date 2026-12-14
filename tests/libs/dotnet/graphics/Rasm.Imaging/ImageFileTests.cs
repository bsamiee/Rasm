using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection<ImageProbeGroup>]
public sealed class ImageFileTests(ImageProbeFixture probe) : IDisposable {
    private static readonly FileMetadata s_metadata = new("Rasm.Imaging.Tests", new DateTimeOffset(2026, 6, 15, 12, 0, 0, TimeSpan.Zero), 300d, Map(("Author", "Rasm"), ("Note", "Codec")));
    private static readonly ColorEncoding s_srgb = new(Gamut.StandardRgb, Transfer.Gamma.Srgb);

    // --- [INTERCHANGE]

    [Fact]
    public async Task FilesOfOtherProgramsReadToTheirKnownColorsAndKeepThemWhenRewrittenAsync() {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        ImmutableArray<SampleReport> samples = await probe.WriteSamplesAsync(_folder.FullName, cancellation);
        Seq<(string Extension, Func<PixelFrame, ImageFile> Built)> writers = [
            (".png", static frame => new ImageFile.Raster(frame, Alpha: true, new RasterCodec.Png(Wide: true))),
            (".tif", static frame => new ImageFile.Tiff(frame, OutputDepth.Float32, Alpha: true)),
            (".exr", static frame => new ImageFile.Exr([new(None, frame, ExrChannels.Rgba)], OutputDepth.Float32, ExrCompression.Zip, Multipart: false)),
        ];

        await Assert.AllAsync(samples, async sample => {
            PixelFrame read = await ImageFile.Read(Path.Combine(_folder.FullName, sample.Name)).RunAsync(cancellation);
            ColorEncoding encoding = new(Gamut.Parse(sample.Gamut, CultureInfo.InvariantCulture), Transfer.Read(sample.Transfer).ThrowIfFail());

            Assert.Equal(new PixelContent.Colors(sample.Associated ? AlphaConvention.Associated : AlphaConvention.Straight, encoding), read.Content);
            AssertClose([.. sample.Pixels.Select(static pixel => new Vector4(pixel.AsSpan()))], MemoryMarshal.Cast<float, Vector4>(read.Block), sample.Tolerance);

            Option<PixelFrame>[] rewritten = [.. await Task.WhenAll(writers.Map(writer => RewrittenAsync(writer.Built(read), sample.Name + writer.Extension, cancellation)))];
            Assert.Contains(rewritten, static frame => frame.IsSome);
            Assert.All(toSeq(rewritten).Somes(), frame => {
                Assert.Equal(Some(encoding), frame.Content.Encoding);
                AssertClose(Associated(read), Associated(frame), 2e-5f);
            });
        });
    }

    private Task<Option<PixelFrame>> RewrittenAsync(ImageFile file, string name, CancellationToken cancellation)
        => (use(() => new FileStream(Path.Combine(_folder.FullName, name), FileMode.Create, FileAccess.ReadWrite)).Bind(stream => file.Write(s_metadata, stream)).Bracket()
                .Bind(_ => ImageFile.Read(Path.Combine(_folder.FullName, name))).Map(Some)
            | @catch(static error => error.Filter<Fault<ImagingReason>>().Head is Fault<ImagingReason> fault && fault.Reason == ImagingReason.Unsupported, static _ => IO.pure(Option<PixelFrame>.None)))
            .RunAsync(cancellation).AsTask();

    // --- [WRITING]

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task PngSamplesAndFieldsReachAnotherReader(bool wide, bool alpha) {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(131, 1100).ThrowIfFail();
        float[] samples = [.. Enumerable.Range(0, extent.Width * extent.Height).SelectMany(static at => new[] { at % 256 / 255f, at * 7 % 256 / 255f, at * 31 % 256 / 255f, 1f })];
        PixelFrame frame = new(default, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, s_srgb), block => samples.CopyTo(block));
        string path = Path.Combine(_folder.FullName, "out.png");

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, alpha, new RasterCodec.Png(wide)).Write(s_metadata, stream).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: true, cancellation);
        int channels = alpha ? 4 : 3;
        double levels = wide ? ushort.MaxValue : byte.MaxValue;
        Assert.Equal((extent.Width, extent.Height, channels, "Codec"), (report.Width, report.Height, report.ChannelNames.Length, report.Attributes["Note"].GetString()));
        Assert.Equal(samples.Where((_, at) => at % 4 < channels).Select(sample => double.Round(sample * levels, MidpointRounding.ToEven)), report.Pixels);
    }

    [Theory]
    [InlineData("luminance", 0.467f, 0.467f, 0.467f)]
    [InlineData("ycbcr-444", 0.7f, 0.4f, 0.2f)]
    [InlineData("ycbcr-422", 0.7f, 0.4f, 0.2f)]
    [InlineData("ycbcr-420", 0.7f, 0.4f, 0.2f)]
    [InlineData("ycbcr-411", 0.7f, 0.4f, 0.2f)]
    [InlineData("ycbcr-410", 0.7f, 0.4f, 0.2f)]
    [InlineData("rgb", 0.7f, 0.4f, 0.2f)]
    [InlineData("cmyk", 0.7f, 0.4f, 0.2f)]
    [InlineData("ycck", 0.7f, 0.4f, 0.2f)]
    public async Task JpegKeepsColorInEveryMode(string mode, float red, float green, float blue) {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        PixelFrame frame = new(default, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, s_srgb), static block => MemoryMarshal.Cast<float, Vector4>(block).Fill(new(0.7f, 0.4f, 0.2f, 1f)));

        PixelFrame read = (await RewrittenAsync(new ImageFile.Raster(frame, Alpha: false, RasterCodec.Jpeg.Validated(95, JpegColor.Get(mode)).ThrowIfFail()), $"{mode}.jpg", cancellation)).IfNone(frame);

        Assert.NotSame(frame, read);
        AssertClose([.. Enumerable.Repeat(new Vector4(red, green, blue, 1f), 64)], MemoryMarshal.Cast<float, Vector4>(read.Block), 0.012f);
    }

    [Fact]
    public async Task ColorsUnderPartialAlphaFlattenInLightAndTransparentOnesVanish() {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelFrame frame = new(default, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, s_srgb), static block => ((float[])[1f, 1f, 1f, 0f, 1f, 1f, 1f, 0.5f]).CopyTo(block));

        PixelFrame read = (await RewrittenAsync(new ImageFile.Raster(frame, Alpha: false, new RasterCodec.Png(Wide: true)), "flat.png", cancellation)).IfNone(frame);

        AssertClose([Vector4.UnitW, new(new Vector3(0.7353569f), 1f)], MemoryMarshal.Cast<float, Vector4>(read.Block), 2e-5f);
    }

    // --- [REFUSALS]

    [Fact]
    public async Task UnreadableFilesAndQualitiesOutOfRangeNameTheirReason() {
        _ = Expect.FailedReason(RasterCodec.Jpeg.Validated(0, JpegColor.Ratio444), ImagingReason.Range);
        _ = Expect.FailedReason(RasterCodec.Jpeg.Validated(101, JpegColor.Ratio444), ImagingReason.Range);

        string bogus = Path.Combine(_folder.FullName, "bogus.bin");
        await File.WriteAllBytesAsync(bogus, [1, 2, 3, 4, 5, 6, 7, 8], TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(ImageFile.Read(bogus), ImagingReason.UnknownFormat);
        _ = await Expect.FailReasonAsync(ImageFile.Read(Path.Combine(_folder.FullName, "missing.png")), ImagingReason.Unreadable);
    }

    // --- [FIXTURES]

    private readonly DirectoryInfo _folder = Directory.CreateTempSubdirectory();

    public void Dispose() => _folder.Delete(recursive: true);

    private static Vector4[] Associated(PixelFrame frame) {
        Vector4[] canvas = new Vector4[frame.Extent.Width * frame.Extent.Height];
        frame.CopyTo(canvas, AlphaConvention.Associated);
        return canvas;
    }

    private static void AssertClose(ReadOnlySpan<Vector4> expected, ReadOnlySpan<Vector4> actual, float tolerance) {
        Assert.Equal(expected.Length, actual.Length);
        Assert.All(expected.ToArray().Zip(actual.ToArray()), pair =>
            Assert.True(Vector4.LessThanOrEqualAll(Vector4.Abs(pair.First - pair.Second), new(tolerance)), string.Create(CultureInfo.InvariantCulture, $"expected {pair.First}, read {pair.Second}")));
    }
}
