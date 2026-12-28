using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using SkiaSharp;
using Xunit;

namespace Rasm.Skia.Tests.Rendering;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DecodingTests(RasterFixture raster) {
    [Fact]
    public void SeekingPastATemporaryFrameRestoresTheUnderlyingPixelsBeforeApplyingTheNextPatch() {
        byte[] gif = [
            .. "GIF89a"u8, 3, 0, 1, 0, 0x81, 0, 0,
            255, 0, 0, 0, 255, 0, 0, 0, 255, 0, 0, 0,
            0x21, 0xf9, 4, 4, 10, 0, 0, 0,
            0x2c, 0, 0, 0, 0, 3, 0, 1, 0, 0, 2, 3, 0x04, 0x41, 0x14, 0,
            0x21, 0xf9, 4, 4, 10, 0, 0, 0,
            0x2c, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 0x4c, 1, 0,
            0x21, 0xf9, 4, 12, 10, 0, 0, 0,
            0x2c, 0, 0, 0, 0, 2, 0, 1, 0, 0, 2, 2, 0x14, 0x55, 0,
            0x21, 0xf9, 4, 4, 10, 0, 0, 0,
            0x2c, 2, 0, 0, 0, 1, 0, 1, 0, 0, 2, 2, 0x4c, 1, 0, 0x3b,
        ];
        using SKData data = SKData.CreateCopy(gif);
        using ImageSource.Encoded film = ImageSource.Encoded.Validated(data).ThrowIfFail();
        SKImageInfo info = raster.Format.WithSize(film.Info.Size);
        using SKSurface target = SKSurface.Create(info);
        Assert.NotNull(target);
        using PaneRenderer renderer = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        Mount mounted = raster.Stage(SKRect.Create(info.Width, info.Height))
            .Show([RasterFixture.Panel(new View.Image(film).Grown())], NodaTime.Duration.Zero).ThrowIfFail().Next;

        Assert.All([1, 2, 3, 6, 7, 9], tick => {
            NodaTime.Duration now = NodaTime.Duration.FromMilliseconds(100 * tick + 50);
            Painting painting = Assert.Single(mounted.Advance(now).Next.Panes).Painting;
            renderer.Render(target.Canvas, painting, PaneBackdrop.Empty, Some(Seq<SKRect>())).Run().Dispose();

            using SKCodec reader = SKCodec.Create(film.Data);
            using SKBitmap reference = new(info);
            SKCodecResult decoded = reader.GetPixels(info, reference.GetPixels(), new SKCodecOptions(tick % reader.FrameCount));
            Assert.Equal(SKCodecResult.Success, decoded);
            using SKPixmap pixels = target.PeekPixels();
            Assert.All(Enumerable.Range(0, info.Width), column => Assert.Equal(reference.GetPixel(column, 0), pixels.GetPixelColor(column, 0)));
        });
    }
}
