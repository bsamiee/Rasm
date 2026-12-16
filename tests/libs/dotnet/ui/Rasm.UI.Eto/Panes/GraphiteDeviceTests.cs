using Eto.Forms;
using Metal;
using Rasm.Testing;
using Rasm.UI.Eto.Panes;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Eto.Tests.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GraphiteDeviceTests {

    // --- [TARGETS]

    private static IMTLTexture Target(GraphiteDevice graphite, SKBitmap pixels) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.BGRA8Unorm,
            (nuint)pixels.Width, (nuint)pixels.Height, mipmapped: false);
        descriptor.StorageMode = MTLStorageMode.Shared;
        descriptor.Usage = MTLTextureUsage.RenderTarget | MTLTextureUsage.ShaderRead;
        IMTLTexture texture = Assert.IsType<IMTLTexture>(graphite.Device.CreateTexture(descriptor), exactMatch: false);
        texture.ReplaceRegion(MTLRegion.Create2D(0, 0, pixels.Width, pixels.Height), 0, pixels.GetPixels(), (nuint)pixels.RowBytes);
        return texture;
    }

    // --- [SUBMISSION]

    [Fact]
    public Task ARefusedBatchDoesNotDrawItsFirstTargetWhenTheNextBatchSubmits()
        => Application.Instance.InvokeAsync(static () => {
            GraphiteDevice graphite = GraphiteDevice.Shared.ThrowIfFail();
            using SKBitmap pixels = new(1, 1, SKColorType.Bgra8888, SKAlphaType.Premul);
            SKColor original = new(152, 104, 32);
            pixels.Erase(original);
            using IMTLTexture first = Target(graphite, pixels);
            using IMTLTexture later = Target(graphite, pixels);
            using SKColorSpace srgb = SKColorSpace.CreateSrgb();
            Fin<Unit> refused = graphite.Draw([
                (first, SKColorType.Bgra8888, srgb, static canvas => canvas.Clear(SKColors.Red)),
                (later, SKColorType.Unknown, srgb, static canvas => canvas.Clear(SKColors.Green)),
            ]);

            graphite.Draw([(later, SKColorType.Bgra8888, srgb, static canvas => canvas.Clear(SKColors.Blue))]).ThrowIfFail();
            using IMTLCommandBuffer completed = Assert.IsType<IMTLCommandBuffer>(graphite.Queue.CommandBuffer(), exactMatch: false);
            completed.Commit();
            completed.WaitUntilCompleted();

            Expect.FailedReason(refused, UIReason.Refused);
            MTLRegion pixel = MTLRegion.Create2D(0, 0, 1, 1);
            later.GetBytes(pixels.GetPixels(), (nuint)pixels.RowBytes, pixel, 0);
            Assert.Equal(SKColors.Blue, pixels.GetPixel(0, 0));
            first.GetBytes(pixels.GetPixels(), (nuint)pixels.RowBytes, pixel, 0);
            Assert.Equal(original, pixels.GetPixel(0, 0));
        });

    // --- [LIFETIME]

    [Fact(Timeout = 15000)]
    public Task ASubmittedImageKeepsItsTextureUntilCompletionAndReleasesItOnceWithoutAnotherDraw() {
        CancellationToken token = TestContext.Current.CancellationToken;
        return Application.Instance.InvokeAsync(() => {
            GraphiteDevice graphite = GraphiteDevice.Shared.ThrowIfFail();
            using SKBitmap pixels = new(1, 1, SKColorType.Bgra8888, SKAlphaType.Premul);
            pixels.Erase(SKColors.Magenta);
            using IMTLTexture source = Target(graphite, pixels);
            pixels.Erase(SKColors.Blue);
            using IMTLTexture destination = Target(graphite, pixels);
            using SKColorSpace srgb = SKColorSpace.CreateSrgb();
            using SKGraphiteBackendTexture backend = SKGraphiteBackendTexture.CreateMetal(pixels.Width, pixels.Height, source.Handle);
            using IMTLSharedEvent gate = Assert.IsType<IMTLSharedEvent>(graphite.Device.CreateSharedEvent(), exactMatch: false);
            using CancellationTokenRegistration unblock = token.Register(() => gate.SignaledValue = 1);
            using IMTLCommandBuffer wait = Assert.IsType<IMTLCommandBuffer>(graphite.Queue.CommandBuffer(), exactMatch: false);
            using IMTLCommandBuffer done = Assert.IsType<IMTLCommandBuffer>(graphite.Queue.CommandBuffer(), exactMatch: false);
            int released = 0;
            wait.EncodeWait(gate, 1);
            wait.Commit();
            try {
                using (SKImage image = Assert.IsType<SKImage>(SKImage.FromTexture(graphite.Recorder, backend, SKColorType.Bgra8888, SKAlphaType.Premul,
                    srgb, () => Interlocked.Increment(ref released)))) {
                    graphite.Draw([(destination, SKColorType.Bgra8888, srgb, canvas => canvas.DrawImage(image, 0f, 0f, SKSamplingOptions.Default))]).ThrowIfFail();
                }

                graphite.CheckAsyncWorkCompletion();
                Assert.Equal(0, Volatile.Read(ref released));
            } finally {
                gate.SignaledValue = 1;
                done.Commit();
                done.WaitUntilCompleted();
            }

            graphite.CheckAsyncWorkCompletion();
            Assert.Equal(1, Volatile.Read(ref released));
            destination.GetBytes(pixels.GetPixels(), (nuint)pixels.RowBytes, MTLRegion.Create2D(0, 0, 1, 1), 0);
            Assert.Equal(SKColors.Magenta, pixels.GetPixel(0, 0));
            graphite.CheckAsyncWorkCompletion();
            Assert.Equal(1, Volatile.Read(ref released));
        });
    }
}
