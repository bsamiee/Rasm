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

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection<ImageProbeGroup>]
public sealed class ImageFileCodecTests(ImageProbeFixture probe) : IDisposable {
    private static readonly FileMetadata s_metadata = new("Rasm.Imaging.Tests", new DateTimeOffset(2026, 6, 15, 12, 0, 0, TimeSpan.Zero), 300d, Map(("Author", "Rasm"), ("Note", "Codec")));

    // --- [PNG]

    [Theory]
    [InlineData(false, false, 8, "uint8")]
    [InlineData(false, true, 8, "uint8")]
    [InlineData(true, false, 16, "uint16")]
    [InlineData(true, true, 16, "uint16")]
    public async Task PngWritesEightAndSixteenBitRgbAndRgbaWithProfilesAndMetadata(bool wide, bool alpha, int expectedBits, string expectedDtype) {
        PixelExtent extent = PixelExtent.Validated(4, 2).ThrowIfFail();
        float[] samples = [
            0.25f, 0.5f, 0.75f, 1f, 0.5f, 0.25f, 0.125f, 0.5f, 1f, 0f, 0.5f, 1f, 0f, 1f, 0.25f, 0.75f,
            0.75f, 0.75f, 0.25f, 1f, 0.125f, 0.875f, 0.5f, 1f, 0.5f, 0.5f, 0.5f, 0.25f, 1f, 1f, 1f, 1f,
        ];
        PixelFrame frame = new(Point.Empty, extent, extent, block => samples.CopyTo(block));
        string path = Path.Combine(_folder.FullName, string.Create(CultureInfo.InvariantCulture, $"out-{expectedBits}-{(alpha ? "rgba" : "rgb")}.png"));
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, Some(new ColorEncoding(Gamut.StandardRgb, Transfer.Gamma.Srgb)), alpha, new RasterCodec.Png(wide)).Write(s_metadata, stream).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: true, cancellation);
        Assert.Equal("png", report.Format);
        Assert.Equal(4, report.Width);
        Assert.Equal(2, report.Height);
        Assert.Equal(expectedDtype, report.Dtype);
        Assert.Equal(alpha ? 4 : 3, report.ChannelNames.Length);
        Assert.Equal("Codec", report.Attributes["Note"].GetString());

        PixelFrame readBack = await ImageFile.Read(path).RunAsync(cancellation);
        Assert.Equal(extent, readBack.Extent);
        float tol = wide ? 2e-3f : 2e-2f;
        Assert.Equal(0.25f, readBack.View.Span[0, 0].X, tol);
        Assert.Equal(0.5f, readBack.View.Span[0, 0].Y, tol);
        Assert.Equal(0.75f, readBack.View.Span[0, 0].Z, tol);
        Assert.Equal(alpha ? 0.5f : 1f, readBack.View.Span[0, 1].W, tol);
    }

    [Theory]
    [InlineData(false, 0.5080784f, 0.7518271f, 1f)]
    [InlineData(true, 0.75f, 1f, 1.3624619f)]
    public async Task PngDecodesCicpReferenceWhiteAndPreservesHighlightsAndAlpha(bool hlg, float white, float peak, float expectedWhite) {
        PixelExtent extent = PixelExtent.Validated(2, 1).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, block => {
            Span<Vector4> pixels = MemoryMarshal.Cast<float, Vector4>(block);
            pixels[0] = new(white, white, white, 0.375f);
            pixels[1] = new(peak, peak, peak, 1f);
        });
        Transfer transfer = hlg ? Transfer.Hlg.High : Transfer.Pq.High;
        string path = Path.Combine(_folder.FullName, hlg ? "hlg.png" : "pq.png");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, Some(new ColorEncoding(Gamut.Rec2020, transfer)), Alpha: true, new RasterCodec.Png(Wide: true)).Write(s_metadata, stream).RunAsync(cancellation);

        PixelFrame decoded = await ImageFile.Read(path).RunAsync(cancellation);
        Assert.Equal(extent, decoded.Extent);
        Assert.InRange(Vector4.Distance(new(expectedWhite, expectedWhite, expectedWhite, 0.375f), decoded.View.Span[0, 0]), 0f, 2e-4f);
        Assert.Equal(2.698716f, decoded.View.Span[0, 1].X, 2e-4f);
    }

    // --- [JPEG]

    [Theory]
    [InlineData("luminance")]
    [InlineData("ycbcr-444")]
    [InlineData("ycbcr-422")]
    [InlineData("ycbcr-420")]
    [InlineData("ycbcr-411")]
    [InlineData("ycbcr-410")]
    [InlineData("rgb")]
    [InlineData("cmyk")]
    [InlineData("ycck")]
    public async Task JpegWritesAllNineColorModesAndValidatesQualityBounds(string modeKey) {
        JpegColor color = JpegColor.Get(modeKey);
        RasterCodec.Jpeg codec = RasterCodec.Jpeg.Validated(95, color).ThrowIfFail();
        PixelExtent extent = PixelExtent.Validated(8, 8).ThrowIfFail();
        PixelFrame frame = new(Point.Empty, extent, extent, static block => MemoryMarshal.Cast<float, Vector4>(block).Fill(new(0.7f, 0.4f, 0.2f, 1f)));
        string path = Path.Combine(_folder.FullName, $"out-{modeKey}.jpg");
        CancellationToken cancellation = TestContext.Current.CancellationToken;

        await using (FileStream stream = File.Create(path))
            await new ImageFile.Raster(frame, Some(new ColorEncoding(Gamut.StandardRgb, Transfer.Gamma.Srgb)), Alpha: false, codec).Write(s_metadata, stream).RunAsync(cancellation);

        ImageReport report = await probe.ReadImageAsync(path, unassociatedAlpha: false, cancellation);
        Assert.Equal("jpeg", report.Format);
        Assert.Equal(8, report.Width);
        Assert.Equal(8, report.Height);

        PixelFrame readBack = await ImageFile.Read(path).RunAsync(cancellation);
        Assert.Equal(extent, readBack.Extent);
    }

    [Fact]
    public async Task RasterRejectsInvalidJpegQualityUnknownFormatAndMissingFiles() {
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
}
