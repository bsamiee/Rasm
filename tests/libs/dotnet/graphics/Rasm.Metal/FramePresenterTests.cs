using System.Numerics;
using Metal;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class ViewportTarget(TestHost host) : IDisposable {
    private readonly FramePresenter _presenter = new(host.Device);
    private readonly IMTLCommandQueue _queue = host.Device.CreateCommandQueue() ?? throw new InvalidOperationException(nameof(IMTLDevice.CreateCommandQueue));

    public PixelExtent Extent { get; } = PixelExtent.Validated(8, 8).ThrowIfFail();

    public Vector4[] Render(
        Vector4 clear, Option<double> sceneDepth, MTLCompareFunction depthCompare, bool blend, Action<FramePresenter, IMTLRenderCommandEncoder, PresentTarget> draw) {
        using IMTLTexture color = TextureSamples.Allocate(host.Device, Extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.RenderTarget);
        using IMTLTexture? depth = sceneDepth.IsSome
            ? TextureSamples.Allocate(host.Device, Extent, MTLPixelFormat.Depth32Float, MTLTextureUsage.RenderTarget, MTLStorageMode.Private)
            : null;
        using IMTLCommandBuffer? command = _queue.CommandBuffer();
        Assert.NotNull(command);
        using MTLRenderPassDescriptor pass = new();
        pass.ColorAttachments[0].Texture = color;
        pass.ColorAttachments[0].LoadAction = MTLLoadAction.Clear;
        pass.ColorAttachments[0].StoreAction = MTLStoreAction.Store;
        pass.ColorAttachments[0].ClearColor = new MTLClearColor(clear.X, clear.Y, clear.Z, clear.W);
        sceneDepth.Iter(distance => {
            MTLRenderPassDepthAttachmentDescriptor? attachment = pass.DepthAttachment;
            Assert.NotNull(attachment);
            attachment.Texture = depth;
            attachment.LoadAction = MTLLoadAction.Clear;
            attachment.ClearDepth = distance;
        });
        PresentTarget target = new(color.PixelFormat, MTLPixelFormat.Invalid, depth?.PixelFormat ?? MTLPixelFormat.Invalid, MTLPixelFormat.Invalid, 1, blend, depthCompare);
        using IMTLRenderCommandEncoder? encoder = command.CreateRenderCommandEncoder(pass);
        Assert.NotNull(encoder);
        draw(_presenter, encoder, target);
        encoder.EndEncoding();
        command.Commit();
        command.WaitUntilCompleted();
        Assert.Equal(MTLCommandBufferStatus.Completed, command.Status);
        return TextureSamples.Read(color);
    }

    public void Dispose() {
        _presenter.Dispose();
        _queue.Dispose();
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FramePresenterTests(TestHost host, ViewportTarget viewport) : IClassFixture<ViewportTarget> {
    [Fact]
    public void VerticalFlipMovesTheImageThroughAFixedViewportClip() {
        PixelExtent extent = viewport.Extent;
        Vector4 green = new(0f, 1f, 0f, 1f);
        Vector4[] colors = PixelSamples.Create(extent.Width, extent.Height, sample =>
            sample.Y < extent.Height / 2 ? new(1f, 0f, 0f, 1f) : new(0f, 0f, 1f, 1f));
        using IMTLTexture source = TextureSamples.Texture(host.Device, extent, colors);
        UnitRect topHalf = new(UnitPoint.Start, UnitPoint.Trailing);

        Vector4[] actual = viewport.Render(green, None, MTLCompareFunction.Always, blend: true,
            (presenter, encoder, target) => presenter.Draw(encoder, target, source, opacity: 0.5f, flipY: true, clip: Some(topHalf)).ThrowIfFail());

        Vector4[] expected = PixelSamples.Create(extent.Width, extent.Height, sample =>
            sample.Y < extent.Height / 2 ? new(0f, 0.5f, 0.5f, 1f) : green);
        Expect.Close(expected, actual, 0.005f);
    }

    [Theory]
    [InlineData(MTLCompareFunction.LessEqual, 0.5f, true)]
    [InlineData(MTLCompareFunction.LessEqual, 0.75f, false)]
    [InlineData(MTLCompareFunction.GreaterEqual, 0.75f, true)]
    [InlineData(MTLCompareFunction.GreaterEqual, 0.25f, false)]
    public void TheSceneDepthComparisonDecidesWhetherASheetIsVisible(MTLCompareFunction comparison, float sheetDepth, bool visible) {
        PixelExtent extent = viewport.Extent;
        using IMTLTexture sheet = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One));
        Camera camera = new(Matrix4x4.Identity, new Projection.Orthographic(extent, ViewWindow.Centered(2f, extent).ThrowIfFail()), None);
        ProjectedFrame frame = new(Matrix4x4.CreateScale(1f, 1f, -1f), camera, sheetDepth, Columns: 1, Rows: 1, SilhouetteThreshold: 0.1f);

        Vector4[] actual = viewport.Render(Vector4.Zero, Some(0.5d), comparison, blend: false,
            (presenter, encoder, target) => presenter.DrawProjected(encoder, target, sheet, None, frame).ThrowIfFail());

        Assert.All(actual, pixel => Assert.Equal(visible ? Vector4.One : Vector4.Zero, pixel));
    }

    [Fact]
    public void ProjectedSheetsInFrontOfTheSceneBlendInDrawingOrder() {
        PixelExtent extent = viewport.Extent;
        using IMTLTexture first = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, static _ => new(1f, 0f, 0f, 1f)));
        using IMTLTexture second = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, static _ => new(0f, 0f, 1f, 1f)));
        Camera camera = new(Matrix4x4.Identity, new Projection.Orthographic(extent, ViewWindow.Centered(2f, extent).ThrowIfFail()), None);
        ProjectedFrame frame = new(Matrix4x4.CreateScale(1f, 1f, -1f), camera, 0.25f, Columns: 1, Rows: 1, SilhouetteThreshold: 0.1f);

        Vector4[] actual = viewport.Render(Vector4.Zero, Some(0.75d), MTLCompareFunction.LessEqual, blend: true, (presenter, encoder, target) => {
            _ = presenter.DrawProjected(encoder, target, first, None, frame, opacity: 0.5f).ThrowIfFail();
            _ = presenter.DrawProjected(encoder, target, second, None, frame with { SheetDepth = 0.5f }, opacity: 0.5f).ThrowIfFail();
        });

        Vector4 blended = new(0.25f, 0f, 0.5f, 0.75f);
        Expect.Close(PixelSamples.Create(extent.Width, extent.Height, _ => blended), actual, 0.005f);
    }

    [Theory]
    [InlineData(float.NaN, false)]
    [InlineData(0f, false)]
    [InlineData(0.5f, false)]
    [InlineData(0.25f, true)]
    public void AProjectedCellIsDrawnOnlyAcrossContinuousPositiveDepth(float lowerDepth, bool visible) {
        PixelExtent extent = viewport.Extent;
        using IMTLTexture sheet = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, static _ => Vector4.One));
        using IMTLTexture depths = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height,
            sample => new Vector4(sample.Y < extent.Height / 2 ? 0.25f : lowerDepth)));
        Camera camera = new(Matrix4x4.Identity, new Projection.Orthographic(extent, ViewWindow.Centered(2f, extent).ThrowIfFail()), None);
        ProjectedFrame frame = new(Matrix4x4.CreateScale(1f, 1f, -1f), camera, 0.25f, Columns: 1, Rows: 1, SilhouetteThreshold: 0.1f);

        Vector4[] actual = viewport.Render(Vector4.Zero, Some(0.75d), MTLCompareFunction.LessEqual, blend: false,
            (presenter, encoder, target) => presenter.DrawProjected(encoder, target, sheet, Some(depths), frame).ThrowIfFail());

        Assert.All(actual, pixel => Assert.Equal(visible ? Vector4.One : Vector4.Zero, pixel));
    }
}
