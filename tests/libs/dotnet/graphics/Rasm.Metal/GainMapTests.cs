using System.Numerics;
using CoreImage;
using ImageIO;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using UniformTypeIdentifiers;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class GainMapReader : IDisposable {
    private readonly CIContext _context = CIContext.Create();
    private readonly CGColorSpace _linear = CGColorSpace.CreateWithName(CGColorSpaceNames.ExtendedLinearSrgb)
        ?? throw new InvalidOperationException(nameof(CGColorSpaceNames.ExtendedLinearSrgb));

    internal CGImage ConstantImage(PixelExtent extent) {
        using CIColor color = new(0.25f, 0.5f, 0.75f);
        using CIImage image = new(color);
        return _context.CreateCGImage(image, new CGRect(0, 0, extent.Width, extent.Height))
            ?? throw new InvalidOperationException(nameof(CIContext.CreateCGImage));
    }

    internal Vector4 Sample(CIImage image, int x, int y) {
        Vector4 pixel = default;
        int format = CIFormat.Rgbaf.GetConstant() ?? throw new InvalidOperationException(nameof(CIFormat.Rgbaf));
        _context.RenderToBitmap(image, (nint)(&pixel), sizeof(Vector4), new CGRect(x, y, 1, 1), format, _linear);
        return pixel;
    }

    public void Dispose() {
        _context.Dispose();
        _linear.Dispose();
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GainMapTests(Fixtures fixtures, GainMapReader reader) : IClassFixture<GainMapReader> {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(128, 64).ThrowIfFail();
    private static readonly ColorEncoding s_linearSrgb = new(Gamut.StandardRgb, new Transfer.Linear());
    private static readonly Vector4 s_shadow = new(0.25f, 0.25f, 0.25f, 1f);
    private static readonly Vector4 s_highlight = new(4f, 4f, 4f, 1f);
    private static readonly PixelFrame s_scene = new(default, s_extent, s_extent, new PixelContent.Colors(AlphaConvention.Associated, s_linearSrgb),
        PixelSamples.Fill(s_extent.Width, s_extent.Height, static sample => sample.X < s_extent.Width / 2 ? s_shadow : s_highlight));

    public static TheoryData<ImageFormat> Containers => [ImageFormat.Heic, ImageFormat.Jpeg];

    [Theory]
    [MemberData(nameof(Containers), DisableDiscoveryEnumeration = true)]
    public async Task ExportedHighlightsStayVisibleInBothStandardAndExpandedDecodes(ImageFormat container) {
        string path = await fixtures.PathAsync(nameof(ExportedHighlightsStayVisibleInBothStandardAndExpandedDecodes) + container.Extension);
        await WriteAsync(path, new ImageFile.GainMap(s_scene, container, 100), FileMetadata.Empty with { Software = Some("Studio") });
        using NSUrl address = NSUrl.FromFilename(path);
        using CGImageSource? source = CGImageSource.FromUrl(address);
        Assert.NotNull(source);
        using CGImage? baseImage = source.CreateImage((int)source.GetPrimaryImageIndex(), new CGImageOptions());
        Assert.NotNull(baseImage);
        using CIImage standard = new(baseImage);
        using NSString? expandToHdr = Dlfcn.GetStringConstant(Dlfcn.dlopen(Constants.CoreImageLibrary, Dlfcn.Mode.Lazy), "kCIImageExpandToHDR");
        Assert.NotNull(expandToHdr);
        using NSMutableDictionary expand = new() { [expandToHdr] = NSNumber.FromBoolean(value: true) };
        using CIImage? expanded = CIImage.FromUrl(address, expand);
        Assert.NotNull(expanded);

        Vector4 baseShadow = reader.Sample(standard, s_extent.Width / 4, s_extent.Height / 2);
        Vector4 baseHighlight = reader.Sample(standard, 3 * s_extent.Width / 4, s_extent.Height / 2);
        Vector4 hdrShadow = reader.Sample(expanded, s_extent.Width / 4, s_extent.Height / 2);
        Vector4 hdrHighlight = reader.Sample(expanded, 3 * s_extent.Width / 4, s_extent.Height / 2);

        Assert.InRange(baseHighlight.X - baseShadow.X, 0.1f, 1f);
        Assert.InRange(baseHighlight.X, 0.5f, 1.02f);
        Expect.Close(s_shadow, hdrShadow, 0.08f);
        Expect.Close(s_highlight, hdrHighlight, 0.7f);
    }

    [Theory]
    [MemberData(nameof(Containers), DisableDiscoveryEnumeration = true)]
    public async Task GainMapReopenExpandsLightInTheDeclaredLinearEncoding(ImageFormat container) {
        string path = await fixtures.PathAsync(nameof(GainMapReopenExpandsLightInTheDeclaredLinearEncoding) + container.Extension);
        await WriteAsync(path, new ImageFile.GainMap(s_scene, container, 100), FileMetadata.Empty with { Software = Some("Studio") });

        PixelFrame decoded = await ImageFile.Read(path).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(s_extent, decoded.Extent);
        Assert.Equal(Some(s_linearSrgb), decoded.Content.Encoding);
        Vector4 bright = decoded.View.Span[s_extent.Height / 2, 3 * s_extent.Width / 4];
        Expect.Close(s_highlight, bright, 0.7f);
    }

    [Fact]
    public async Task AHeicSavedAsJpegKeepsItsGainMapAndItsStandardPicture() {
        string heic = await fixtures.PathAsync("phone.heic");
        string jpeg = await fixtures.PathAsync("phone.jpg");
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        await WriteAsync(heic, new ImageFile.GainMap(s_scene, ImageFormat.Heic, 100), FileMetadata.Empty with { Software = Some("Studio") });

        await ImageFile.Open(heic, image => image.Save(jpeg, OutputDepth.UInt8)).RunAsync(cancellation);

        PixelFrame light = await ImageFile.Read(jpeg).RunAsync(cancellation);
        (PixelFrame before, PixelFrame after) = (await StandardAsync(heic), await StandardAsync(jpeg));
        Assert.Equal(Some(s_linearSrgb), light.Content.Encoding);
        Expect.Close(s_highlight, light.View.Span[s_extent.Height / 2, 3 * s_extent.Width / 4], 0.7f);
        Expect.Close(before.View.Span[s_extent.Height / 2, 3 * s_extent.Width / 4], after.View.Span[s_extent.Height / 2, 3 * s_extent.Width / 4], 0.03f);
        Assert.Equal(Some("Studio"), (await ImageFile.Metadata(jpeg).RunAsync(cancellation)).Software);

        async Task<PixelFrame> StandardAsync(string path)
            => await ImageFile.Open(path, static image => IO.lift(image.Standard.ToFin(Errors.None)).Bind(static standard => standard).Bind(static pixels => pixels.Cut())).RunAsync(cancellation);
    }

    [Theory]
    [MemberData(nameof(Containers), DisableDiscoveryEnumeration = true)]
    public async Task CaptureTimeAndCreditSurviveExportWithoutASoftwareTag(ImageFormat container) {
        DateTimeOffset capture = new(2026, 4, 3, 10, 9, 8, TimeSpan.Zero);
        FileMetadata metadata = new(None, Some(capture), None, Map(("Credit", "North: Studio")));
        string path = await fixtures.PathAsync(nameof(CaptureTimeAndCreditSurviveExportWithoutASoftwareTag) + container.Extension);
        await WriteAsync(path, new ImageFile.GainMap(s_scene, container, 100), metadata);

        using NSUrl address = NSUrl.FromFilename(path);
        using CGImageSource? reopened = CGImageSource.FromUrl(address);
        Assert.NotNull(reopened);
        using NSDictionary? properties = reopened.CopyProperties(new CGImageOptions(), (int)reopened.GetPrimaryImageIndex());
        Assert.NotNull(properties);
        NSDictionary tiff = Assert.IsType<NSDictionary>(properties[ImageIO.CGImageProperties.TIFFDictionary], exactMatch: false);
        Assert.Equal("Credit: North: Studio", tiff[ImageIO.CGImageProperties.TIFFImageDescription]?.ToString());
        Assert.Equal("2026:04:03 10:09:08", tiff[ImageIO.CGImageProperties.TIFFDateTime]?.ToString());
        Assert.Null(tiff[ImageIO.CGImageProperties.TIFFSoftware]);
    }

    [Fact]
    public async Task MetadataFallbackReadsTheTagFromANativeHeifFile() {
        string path = await fixtures.PathAsync(nameof(MetadataFallbackReadsTheTagFromANativeHeifFile) + ImageFormat.Heic.Extension);
        const string Software = "Field camera";
        using NSUrl address = NSUrl.FromFilename(path);
        using CGImage image = reader.ConstantImage(s_extent);
        using CGImageDestination? destination = CGImageDestination.Create(address, UTTypes.Heic.Identifier, 1);
        Assert.NotNull(destination);
        destination.AddImage(image, new CGImageDestinationOptions { TiffDictionary = new CGImagePropertiesTiff { Software = Software } });
        Assert.True(destination.Close());

        FileMetadata metadata = await ImageFile.Metadata(path).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(Some(Software), metadata.Software);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(101)]
    public async Task OutOfRangeQualityIsRefusedBeforeAnyBytesAreWritten(int quality) {
        await using MemoryStream stream = new();
        ImageFile image = new ImageFile.GainMap(s_scene, ImageFormat.Jpeg, quality);

        await Expect.FailReasonAsync(image.Write(FileMetadata.Empty, stream), ImagingReason.Range);

        Assert.Equal(0L, stream.Length);
    }

    private static async Task WriteAsync(string path, ImageFile image, FileMetadata metadata) {
        await using FileStream output = File.Create(path);
        await image.Write(metadata, output).RunAsync(TestContext.Current.CancellationToken);
    }
}
