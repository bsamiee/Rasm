using Eto.Forms;
using Metal;
using Rasm.Testing;
using Rasm.Presentation.Eto.Panes;
using SkiaSharp;
using Xunit;

namespace Rasm.Presentation.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GraphiteDeviceTests {

    [Fact]
    public Task ARefusedBatchDoesNotDrawItsFirstTargetWhenTheNextBatchSubmits()
        => Application.Instance.InvokeAsync(static () => {
            GraphiteDevice graphite = GraphiteDevice.Shared.ThrowIfFail();
            using SKBitmap pixels = new(1, 1, SKColorType.Bgra8888, SKAlphaType.Premul);
            SKColor original = new(152, 104, 32);
            IMTLTexture Target(SKColor color) {
                pixels.Erase(color);
                using MTLTextureDescriptor descriptor = new() {
                    PixelFormat = MTLPixelFormat.BGRA8Unorm, Width = (nuint)pixels.Width, Height = (nuint)pixels.Height,
                    StorageMode = MTLStorageMode.Shared, Usage = MTLTextureUsage.RenderTarget | MTLTextureUsage.ShaderRead,
                };
                IMTLTexture texture = Assert.IsType<IMTLTexture>(graphite.Device.CreateTexture(descriptor), exactMatch: false);
                texture.ReplaceRegion(MTLRegion.Create2D(0, 0, pixels.Width, pixels.Height), 0, pixels.GetPixels(), (nuint)pixels.RowBytes);
                return texture;
            }

            using IMTLTexture first = Target(original);
            using IMTLTexture later = Target(original);
            using SKColorSpace srgb = SKColorSpace.CreateSrgb();
            Fin<Unit> refused = graphite.Draw([
                (first, SKColorType.Bgra8888, srgb, static canvas => canvas.Clear(SKColors.Red)),
                (later, SKColorType.Unknown, srgb, static canvas => canvas.Clear(SKColors.Green)),
            ]);

            graphite.Draw([(later, SKColorType.Bgra8888, srgb, static canvas => canvas.Clear(SKColors.Blue))]).ThrowIfFail();
            using IMTLCommandBuffer completed = Assert.IsType<IMTLCommandBuffer>(graphite.Queue.CommandBuffer(), exactMatch: false);
            completed.Commit();
            completed.WaitUntilCompleted();

            Expect.FailedReason(refused, PresentationReason.Refused);
            MTLRegion pixel = MTLRegion.Create2D(0, 0, 1, 1);
            later.GetBytes(pixels.GetPixels(), (nuint)pixels.RowBytes, pixel, 0);
            Assert.Equal(SKColors.Blue, pixels.GetPixel(0, 0));
            first.GetBytes(pixels.GetPixels(), (nuint)pixels.RowBytes, pixel, 0);
            Assert.Equal(original, pixels.GetPixel(0, 0));
        });
}
