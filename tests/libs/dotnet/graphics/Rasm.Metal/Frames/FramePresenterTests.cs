using System.Numerics;
using Metal;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Frames;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FramePresenterTests(TestHost host) {
    private static readonly Vector4 s_green = new(0f, 1f, 0f, 1f);
    private static readonly PixelExtent s_extent = PixelExtent.Validated(8, 8).ThrowIfFail();
    private static readonly Camera s_camera = new(Matrix4x4.Identity, new LensProjection.Orthographic(s_extent, ViewWindow.Centered(2f, s_extent).ThrowIfFail()), None);

    private static PictureView Standing(double meters) => new(Matrix4x4.CreateScale(1f, 1f, -1f), s_camera, UnitsNet.Length.FromMeters(meters));

    private async Task<Vector4[]> RenderAsync(bool metal4, Vector4 clear, Option<double> sceneDepth, params PresentedPicture[] pictures) {
        FramePresenter presenter = TestHost.Renderer.Presenter;
        using IMTLTexture color = TextureSamples.Allocate(host.Device, s_extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.RenderTarget);
        using IMTLTexture? depth = sceneDepth.IsSome
            ? TextureSamples.Allocate(host.Device, s_extent, MTLPixelFormat.Depth32Float, MTLTextureUsage.RenderTarget, MTLStorageMode.Private)
            : null;
        await (metal4 ? WithMetal4Async() : WithMetal3Async());
        return TextureSamples.Read(color);

        void Attach(MTLRenderPassColorAttachmentDescriptorArray colors, MTLRenderPassDepthAttachmentDescriptor? depths) {
            (colors[0].Texture, colors[0].LoadAction, colors[0].StoreAction) = (color, MTLLoadAction.Clear, MTLStoreAction.Store);
            colors[0].ClearColor = new MTLClearColor(clear.X, clear.Y, clear.Z, clear.W);
            sceneDepth.Iter(distance => {
                Assert.NotNull(depths);
                (depths.Texture, depths.LoadAction, depths.ClearDepth) = (depth, MTLLoadAction.Clear, distance);
            });
        }

        async Task WithMetal3Async() {
            using MTLRenderPassDescriptor pass = new();
            Attach(pass.ColorAttachments, pass.DepthAttachment);
            using IMTLCommandQueue queue = Assert.IsType<IMTLCommandQueue>(host.Device.CreateCommandQueue(), exactMatch: false);
            using IMTLCommandBuffer commands = Assert.IsType<IMTLCommandBuffer>(queue.CommandBuffer(), exactMatch: false);
            using IMTLRenderCommandEncoder encoder = Assert.IsType<IMTLRenderCommandEncoder>(commands.CreateRenderCommandEncoder(pass), exactMatch: false);
            PassAttachments target = PassAttachments.Of(pass);
            toSeq(pictures).Iter(picture => presenter.Draw(encoder, target, picture).ThrowIfFail());
            encoder.EndEncoding();
            commands.Commit();
            await Task.Run(commands.WaitUntilCompleted, TestContext.Current.CancellationToken);
            Assert.Equal(MTLCommandBufferStatus.Completed, commands.Status);
        }

        async Task WithMetal4Async() {
            using MTL4RenderPassDescriptor pass = new();
            Attach(pass.ColorAttachments, pass.DepthAttachment);
            using IMTL4CommandQueue queue = Assert.IsType<IMTL4CommandQueue>(host.Device.CreateMTL4CommandQueue(), exactMatch: false);
            using IMTL4CommandAllocator allocator = Assert.IsType<IMTL4CommandAllocator>(host.Device.CreateCommandAllocator(), exactMatch: false);
            using IMTL4CommandBuffer commands = Assert.IsType<IMTL4CommandBuffer>(host.Device.CreateCommandBuffer(), exactMatch: false);
            using MTLResidencySetDescriptor described = new();
            using IMTLResidencySet attachments = Assert.IsType<IMTLResidencySet>(host.Device.CreateResidencySet(described, out NSError _), exactMatch: false);
            attachments.AddAllocations([color, .. Optional(depth).ToSeq()]);
            attachments.Commit();
            commands.BeginCommandBuffer(allocator);
            commands.UseResidencySet(attachments);
            using IMTL4RenderCommandEncoder encoder = Assert.IsType<IMTL4RenderCommandEncoder>(commands.CreateRenderCommandEncoder(pass), exactMatch: false);
            using MTL4CommitOptions commit = new();
            GpuCommands recording = new(commit);
            PassAttachments target = PassAttachments.Of(pass);
            toSeq(pictures).Iter(picture => presenter.Draw(encoder, recording, target, picture).ThrowIfFail());
            encoder.EndEncoding();
            commands.EndCommandBuffer();
            TaskCompletionSource<string?> ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
            commit.AddFeedbackHandler(feedback => ended.SetResult(feedback.Error?.LocalizedDescription));
            queue.Commit(commit, commands);
            Assert.Null(await ended.Task.WaitAsync(TestContext.Current.CancellationToken));
        }
    }

    // --- [PICTURES]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ATextureStoredBottomUpTurnsOverWithinItsCropAndShowsWhatLiesToTheLeftOfItsEdge(bool metal4) {
        using IMTLTexture source = TextureSamples.Texture(host.Device, s_extent, PixelSamples.Create(s_extent.Width, s_extent.Height, static sample =>
            sample.Y < s_extent.Height / 2 ? new(1f, 0f, 0f, 1f) : new(0f, 0f, 1f, 1f)));

        Vector4[] actual = await RenderAsync(metal4, s_green, None, new PresentedPicture(source, PresentedPicture.Whole) {
            Opacity = 0.5f, BottomUp = true, Crop = Some(new UnitRect(UnitPoint.Start, UnitPoint.Trailing)), Edge = Some(new UnitLine(UnitPoint.Top, UnitPoint.Bottom)),
        });

        Expect.Close(PixelSamples.Create(s_extent.Width, s_extent.Height, static sample =>
            sample.Y < s_extent.Height / 2 && sample.X >= s_extent.Width / 2 ? new(0f, 0.5f, 0.5f, 1f) : s_green), actual, 0.005f);
    }

    // --- [DEPTH]

    [Theory]
    [InlineData(false, MTLCompareFunction.LessEqual, 0.5d, true)]
    [InlineData(false, MTLCompareFunction.LessEqual, 0.75d, false)]
    [InlineData(false, MTLCompareFunction.GreaterEqual, 0.75d, true)]
    [InlineData(false, MTLCompareFunction.GreaterEqual, 0.25d, false)]
    [InlineData(true, MTLCompareFunction.LessEqual, 0.75d, false)]
    public async Task TheSceneDepthComparisonDecidesWhetherASheetIsVisible(bool metal4, MTLCompareFunction comparison, double distance, bool visible) {
        using IMTLTexture sheet = host.Texture(s_extent, Vector4.One);

        Vector4[] actual = await RenderAsync(metal4, Vector4.Zero, Some(0.5d),
            new PresentedPicture(sheet, Standing(distance) with { DepthCompare = comparison }) { Blends = false });

        Assert.All(actual, pixel => Assert.Equal(visible ? Vector4.One : Vector4.Zero, pixel));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ProjectedSheetsInFrontOfTheSceneBlendInDrawingOrder(bool metal4) {
        using IMTLTexture first = host.Texture(s_extent, new(1f, 0f, 0f, 1f));
        using IMTLTexture second = host.Texture(s_extent, new(0f, 0f, 1f, 1f));

        Vector4[] actual = await RenderAsync(metal4, Vector4.Zero, Some(0.75d),
            new PresentedPicture(first, Standing(0.25d)) { Opacity = 0.5f }, new PresentedPicture(second, Standing(0.5d)) { Opacity = 0.5f });

        Expect.Close(PixelSamples.Create(s_extent.Width, s_extent.Height, new Vector4(0.25f, 0f, 0.5f, 0.75f)), actual, 0.005f);
    }

    [Theory]
    [InlineData(false, float.NaN, false)]
    [InlineData(false, 0f, false)]
    [InlineData(false, 0.5f, false)]
    [InlineData(true, 0.25f, true)]
    public async Task AProjectedCellIsDrawnOnlyAcrossContinuousPositiveDepth(bool metal4, float lowerDepth, bool visible) {
        using IMTLTexture sheet = host.Texture(s_extent, Vector4.One);
        using IMTLTexture depths = TextureSamples.Texture(host.Device, s_extent, PixelSamples.Create(s_extent.Width, s_extent.Height,
            sample => new Vector4(sample.Y < s_extent.Height / 2 ? 0.25f : lowerDepth)));

        Vector4[] actual = await RenderAsync(metal4, Vector4.Zero, Some(0.75d),
            new PresentedPicture(sheet, Standing(0.25d) with { Surface = (depths, 1, 1, UnitsNet.Length.FromMeters(0.1d)) }) { Blends = false });

        Assert.All(actual, pixel => Assert.Equal(visible ? Vector4.One : Vector4.Zero, pixel));
    }
}
