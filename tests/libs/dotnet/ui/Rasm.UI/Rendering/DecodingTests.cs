using System.Diagnostics.CodeAnalysis;
using System.Text;
using Rasm.Testing;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DecodingTests {

    [Fact]
    public void LoadsSyntheticPngSvgLottieAndRejectsCorruptData() {
        using Shaping shaping = new();
        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SKImageInfo info = new(64, 64, SKColorType.Rgba8888, SKAlphaType.Premul, srgb);

        using SKData garbage = SKData.CreateCopy("not an image"u8);
        Expect.FailedReason(ImageSource.Encoded.Validated(garbage), UIReason.Unreadable);

        using SKSurface sourceSurface = SKSurface.Create(new SKImageInfo(16, 12, SKColorType.Rgba8888, SKAlphaType.Premul, srgb));
        sourceSurface.Canvas.Clear(SKColors.MediumSeaGreen);
        using SKImage snapshot = sourceSurface.Snapshot();
        using SKData png = snapshot.Encode(SKEncodedImageFormat.Png, 100);
        ImageSource.Encoded encoded = ImageSource.Encoded.Validated(png).ThrowIfFail();
        Assert.Equal(16, encoded.Info.Width);
        Assert.Equal(12, encoded.Info.Height);

        Decoding decoding = new(info, shaping, static req => Optional(SKSurface.Create(req)));
        using Decoded decoded = decoding.Decode((encoded, new SKSizeI(16, 12))).ThrowIfFail();
        Assert.False(decoded.Animated);
        Assert.Equal(16, decoded.At(NodaTime.Duration.Zero).Width);

        using SKData svgData = SKData.CreateCopy("<svg xmlns='http://www.w3.org/2000/svg' width='20' height='20'><circle cx='10' cy='10' r='8' fill='currentColor'/></svg>"u8);
        Icon.Art svgGlyph = new("dot", svgData);
        using LoadedMedia loadedSvg = decoding.Load(new ArtKey.Vector(svgGlyph, Shaded: false, Some(SKColors.Red), [], [])).ThrowIfFail();
        Assert.False(loadedSvg.Animated);
        Assert.True(loadedSvg.Still.IsSome);

        using SKData lottieData = JsonData("""{"v":"5.7.4","fr":30,"ip":0,"op":30,"w":24,"h":24,"layers":[]}""");
        Icon.Art lottieGlyph = new("anim", lottieData);
        using LoadedMedia loadedLottie = decoding.Load(new ArtKey.Lottie(lottieGlyph, Shaded: false)).ThrowIfFail();
        Assert.True(loadedLottie.Animated);
        loadedLottie.Seek(NodaTime.Duration.FromMilliseconds(250));

        using SKData zeroLottieData = JsonData("""{"v":"5.7.4","fr":30,"ip":0,"op":0,"w":24,"h":24,"layers":[]}""");
        Icon.Art zeroLottieGlyph = new("zero-anim", zeroLottieData);
        using LoadedMedia zeroLottie = decoding.Load(new ArtKey.Lottie(zeroLottieGlyph, Shaded: false)).ThrowIfFail();
        zeroLottie.Seek(NodaTime.Duration.FromMilliseconds(100));
    }

    private static SKData JsonData([StringSyntax(StringSyntaxAttribute.Json)] string json) => SKData.CreateCopy(Encoding.UTF8.GetBytes(json));
}
