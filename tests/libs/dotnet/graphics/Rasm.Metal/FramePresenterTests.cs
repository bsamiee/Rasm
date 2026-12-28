using System.Numerics;
using Foundation;
using Metal;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class PresentationTarget : IDisposable {
    private readonly IMTLDevice _device;
    private readonly PipelineCache _pipelines;
    private readonly TexturePool _textures;
    private readonly FramePresenter _presenter;

    public PresentationTarget(TestHost host) {
        (_device, _pipelines, _textures) = (host.Device, new PipelineCache(host.Device), new TexturePool(host.Device));
        _presenter = new FramePresenter(_pipelines, _textures);
    }

    public PixelExtent Extent { get; } = PixelExtent.Validated(8, 8).ThrowIfFail();

    public PictureView View => new(Matrix4x4.CreateScale(1f, 1f, -1f),
        new Camera(Matrix4x4.Identity, new Projection.Orthographic(Extent, ViewWindow.Centered(2f, Extent).ThrowIfFail()), None));

    public IMTLTexture Sheet(Vector4 color) => TextureSamples.Texture(_device, Extent, PixelSamples.Create(Extent.Width, Extent.Height, _ => color));

    public async Task<Vector4[]> RenderAsync(bool metal4, Vector4 clear, Option<double> sceneDepth, params PresentedPicture[] pictures) {
        using IMTLTexture color = TextureSamples.Allocate(_device, Extent, MTLPixelFormat.RGBA32Float, MTLTextureUsage.RenderTarget);
        using IMTLTexture? depth = sceneDepth.IsSome
            ? TextureSamples.Allocate(_device, Extent, MTLPixelFormat.Depth32Float, MTLTextureUsage.RenderTarget, MTLStorageMode.Private)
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
            using IMTLCommandQueue queue = Assert.IsType<IMTLCommandQueue>(_device.CreateCommandQueue(), exactMatch: false);
            using IMTLCommandBuffer commands = Assert.IsType<IMTLCommandBuffer>(queue.CommandBuffer(), exactMatch: false);
            using IMTLRenderCommandEncoder encoder = Assert.IsType<IMTLRenderCommandEncoder>(commands.CreateRenderCommandEncoder(pass), exactMatch: false);
            toSeq(pictures).Iter(picture => _presenter.Draw(new RenderEncoder(encoder), PassAttachments.Of(pass), picture).ThrowIfFail().Dispose());
            encoder.EndEncoding();
            commands.Commit();
            await Task.Run(commands.WaitUntilCompleted);
            Assert.Equal(MTLCommandBufferStatus.Completed, commands.Status);
        }

        async Task WithMetal4Async() {
            using MTL4RenderPassDescriptor pass = new();
            Attach(pass.ColorAttachments, pass.DepthAttachment);
            using IMTL4CommandQueue queue = Assert.IsType<IMTL4CommandQueue>(_device.CreateMTL4CommandQueue(), exactMatch: false);
            using IMTL4CommandAllocator allocator = Assert.IsType<IMTL4CommandAllocator>(_device.CreateCommandAllocator(), exactMatch: false);
            using IMTL4CommandBuffer commands = Assert.IsType<IMTL4CommandBuffer>(_device.CreateCommandBuffer(), exactMatch: false);
            using MTLResidencySetDescriptor described = new();
            using IMTLResidencySet attachments = Assert.IsType<IMTLResidencySet>(_device.CreateResidencySet(described, out NSError _), exactMatch: false);
            attachments.AddAllocations([color, .. Optional(depth).ToSeq()]);
            attachments.Commit();
            commands.BeginCommandBuffer(allocator);
            commands.UseResidencySet(attachments);
            using IMTL4RenderCommandEncoder encoder = Assert.IsType<IMTL4RenderCommandEncoder>(commands.CreateRenderCommandEncoder(pass), exactMatch: false);
            using MTL4CommitOptions commit = new();
            toSeq(pictures).Iter(picture => new GpuCommands(commit).Keep(_presenter.Draw(new RenderEncoder(encoder), PassAttachments.Of(pass), picture).ThrowIfFail()));
            encoder.EndEncoding();
            commands.EndCommandBuffer();
            TaskCompletionSource<string?> ended = new(TaskCreationOptions.RunContinuationsAsynchronously);
            commit.AddFeedbackHandler(feedback => ended.SetResult(feedback.Error?.LocalizedDescription));
            queue.Commit(commit, commands);
            Assert.Null(await ended.Task.WaitAsync(TestContext.Current.CancellationToken));
        }
    }

    public void Dispose() {
        ((IDisposable)_textures).Dispose();
        _pipelines.Dispose();
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FramePresenterTests(TestHost host, PresentationTarget target) : IClassFixture<PresentationTarget> {
    private static readonly Vector4 s_green = new(0f, 1f, 0f, 1f);

    // --- [PICTURES]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ATextureStoredBottomUpTurnsOverWithinAFixedCrop(bool metal4) {
        PixelExtent extent = target.Extent;
        using IMTLTexture source = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height, sample =>
            sample.Y < extent.Height / 2 ? new(1f, 0f, 0f, 1f) : new(0f, 0f, 1f, 1f)));

        Vector4[] actual = await target.RenderAsync(metal4, s_green, None, new PresentedPicture(source, new PicturePlace.Whole()) {
            Opacity = 0.5f, BottomUp = true, Crop = Some(new UnitRect(UnitPoint.Start, UnitPoint.Trailing)),
        });

        Expect.Close(PixelSamples.Create(extent.Width, extent.Height, sample => sample.Y < extent.Height / 2 ? new(0f, 0.5f, 0.5f, 1f) : s_green), actual, 0.005f);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnEdgeRunningDownShowsTheRightHalfWhichLiesToItsLeft(bool metal4) {
        PixelExtent extent = target.Extent;
        using IMTLTexture source = target.Sheet(Vector4.One);

        Vector4[] actual = await target.RenderAsync(metal4, s_green, None, new PresentedPicture(source, new PicturePlace.Sheet(new(-1f, 1f), new(1f, -1f))) {
            Edge = Some(new UnitLine(UnitPoint.Top, UnitPoint.Bottom)),
        });

        Assert.Equal(PixelSamples.Create(extent.Width, extent.Height, sample => sample.X < extent.Width / 2 ? s_green : Vector4.One), actual);
    }

    // --- [DEPTH]

    [Theory]
    [InlineData(false, MTLCompareFunction.LessEqual, 0.5d, true)]
    [InlineData(false, MTLCompareFunction.LessEqual, 0.75d, false)]
    [InlineData(false, MTLCompareFunction.GreaterEqual, 0.75d, true)]
    [InlineData(false, MTLCompareFunction.GreaterEqual, 0.25d, false)]
    [InlineData(true, MTLCompareFunction.LessEqual, 0.5d, true)]
    [InlineData(true, MTLCompareFunction.LessEqual, 0.75d, false)]
    public async Task TheSceneDepthComparisonDecidesWhetherASheetIsVisible(bool metal4, MTLCompareFunction comparison, double distance, bool visible) {
        using IMTLTexture sheet = target.Sheet(Vector4.One);

        Vector4[] actual = await target.RenderAsync(metal4, Vector4.Zero, Some(0.5d),
            new PresentedPicture(sheet, new PicturePlace.Standing(target.View with { DepthCompare = comparison }, UnitsNet.Length.FromMeters(distance))) { Blends = false });

        Assert.All(actual, pixel => Assert.Equal(visible ? Vector4.One : Vector4.Zero, pixel));
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public async Task ASheetHidesOneDrawnBehindItLaterOnlyWhereItWritesItsDepth(bool metal4, bool writes) {
        PixelExtent extent = target.Extent;
        using IMTLTexture first = target.Sheet(new(1f, 0f, 0f, 1f));
        using IMTLTexture second = target.Sheet(new(0f, 0f, 1f, 1f));

        Vector4[] actual = await target.RenderAsync(metal4, Vector4.Zero, Some(0.75d),
            new PresentedPicture(first, new PicturePlace.Standing(target.View with { WritesDepth = writes }, UnitsNet.Length.FromMeters(0.25d))) { Opacity = 0.5f },
            new PresentedPicture(second, new PicturePlace.Standing(target.View, UnitsNet.Length.FromMeters(0.5d))) { Opacity = 0.5f });

        Vector4 expected = writes ? new(0.5f, 0f, 0f, 0.5f) : new(0.25f, 0f, 0.5f, 0.75f);
        Expect.Close(PixelSamples.Create(extent.Width, extent.Height, _ => expected), actual, 0.005f);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ASectionHidesWhatLiesOnItsPositiveSide(bool metal4) {
        PixelExtent extent = target.Extent;
        using IMTLTexture sheet = target.Sheet(Vector4.One);
        PictureView cut = target.View with { Sections = new Vector4[] { new(0f, 0f, 0f, -1f), Vector4.UnitX } };

        Vector4[] actual = await target.RenderAsync(metal4, s_green, Some(0.75d), new PresentedPicture(sheet, new PicturePlace.Standing(cut, UnitsNet.Length.FromMeters(0.5d))));

        Assert.Equal(PixelSamples.Create(extent.Width, extent.Height, sample => sample.X < extent.Width / 2 ? Vector4.One : s_green), actual);
    }

    [Theory]
    [InlineData(false, float.NaN, false)]
    [InlineData(false, 0f, false)]
    [InlineData(false, 0.5f, false)]
    [InlineData(false, 0.25f, true)]
    [InlineData(true, 0.5f, false)]
    [InlineData(true, 0.25f, true)]
    public async Task AWornCellIsDrawnOnlyAcrossContinuousPositiveDepth(bool metal4, float lowerDepth, bool visible) {
        PixelExtent extent = target.Extent;
        using IMTLTexture sheet = target.Sheet(Vector4.One);
        using IMTLTexture depths = TextureSamples.Texture(host.Device, extent, PixelSamples.Create(extent.Width, extent.Height,
            sample => new Vector4(sample.Y < extent.Height / 2 ? 0.25f : lowerDepth)));

        Vector4[] actual = await target.RenderAsync(metal4, Vector4.Zero, Some(0.75d),
            new PresentedPicture(sheet, new PicturePlace.Worn(target.View, depths, Columns: 1, Rows: 1, UnitsNet.Length.FromMeters(0.1d))) { Blends = false });

        Assert.All(actual, pixel => Assert.Equal(visible ? Vector4.One : Vector4.Zero, pixel));
    }
}
