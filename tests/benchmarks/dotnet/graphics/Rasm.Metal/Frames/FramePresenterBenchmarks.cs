using System.Diagnostics.Metrics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;

namespace Rasm.Metal.Benchmarks.Frames;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("FramePresenter", "Metal", CpuCounterDiagnoser.ProcessCounters)]
public class FramePresenterBenchmarks {
    private static readonly Meter s_metrics = new(nameof(FramePresenterBenchmarks));
    private static readonly Histogram<double> s_gpuDuration = s_metrics.CreateHistogram<double>("metal.gpu.duration", "s");
    private static readonly Histogram<double> s_scheduleDuration = s_metrics.CreateHistogram<double>("metal.schedule.duration", "s");

    private EnvIO? _scope;
    private MetalRenderer? _renderer;
    private IMTLTexture? _picture;
    private IMTLTexture? _target;
    private Half[] _source = [];

    [Params(MTLPixelFormat.RGBA16Float, MTLPixelFormat.RGBA32Float)]
    public MTLPixelFormat Format { get; init; }

    // --- [LIFECYCLE]

    [GlobalSetup]
    public void Prepare() {
        PixelExtent extent = Plates.Extent(PictureSize.Delivery4K);
        EnvIO scope = EnvIO.New(token: CancellationToken.None);
        _scope = scope;
        IMTLDevice device = MTLDevice.SystemDefault ?? throw new PlatformNotSupportedException(nameof(MTLDevice.SystemDefault));
        _renderer = use(MetalRenderer.For(device)).Run(scope);
        _source = [.. Enumerable.Range(0, extent.Width * extent.Height).SelectMany(at => Shaded(at % extent.Width, at / extent.Width))];
        IMTLTexture picture = Allocated(Format, MTLTextureUsage.ShaderRead);
        Fill(picture);
        (_picture, _target) = (picture, Allocated(MTLPixelFormat.RGBA16Float, MTLTextureUsage.RenderTarget));
        _ = Draw();
        RequireShown();

        static Half[] Shaded(int x, int y) => [(Half)(x % 256 / 256f), (Half)(y % 256 / 256f), (Half)0.25f, Half.One];

        IMTLTexture Allocated(MTLPixelFormat format, MTLTextureUsage usage) {
            using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(format, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
            (descriptor.StorageMode, descriptor.Usage) = (MTLStorageMode.Shared, usage);
            return device.CreateTexture(descriptor) ?? throw new InvalidOperationException(nameof(IMTLDevice.CreateTexture));
        }
    }

    [Benchmark]
    public Unit Draw() {
        MetalRenderer renderer = DigestValidator.Required(_renderer);
        using MTLRenderPassDescriptor pass = new();
        MTLRenderPassColorAttachmentDescriptor color = pass.ColorAttachments[0];
        (color.Texture, color.LoadAction, color.StoreAction) = (DigestValidator.Required(_target), MTLLoadAction.Clear, MTLStoreAction.Store);
        using IMTLCommandBuffer commands = renderer.Queue.CommandBuffer() ?? throw new InvalidOperationException(nameof(IMTLCommandQueue.CommandBuffer));
        using IMTLRenderCommandEncoder encoder = commands.CreateRenderCommandEncoder(pass) ?? throw new InvalidOperationException(nameof(IMTLCommandBuffer.CreateRenderCommandEncoder));
        _ = renderer.Presenter.Draw(encoder, PassAttachments.Of(pass), new PresentedPicture(DigestValidator.Required(_picture), PresentedPicture.Whole)).ThrowIfFail();
        encoder.EndEncoding();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        commands.Commit();
        commands.WaitUntilCompleted();
        DigestValidator.RequireEqual(nameof(Draw), MTLCommandBufferStatus.Completed, commands.Status);
        s_gpuDuration.Record(commands.GpuEndTime - commands.GpuStartTime);
        s_scheduleDuration.Record(commands.KernelEndTime - commands.KernelStartTime);
        return unit;
    }

    [GlobalCleanup]
    public void Verify() {
        using EnvIO released = DigestValidator.Required(_scope);
        using IMTLTexture picture = DigestValidator.Required(_picture);
        using IMTLTexture target = DigestValidator.Required(_target);
        RequireShown();
    }

    // --- [VERIFICATION]

    private void Fill(IMTLTexture picture) {
        ReadOnlySpan<byte> bytes = Format is MTLPixelFormat.RGBA32Float
            ? MemoryMarshal.AsBytes(System.Array.ConvertAll(_source, static lane => (float)lane).AsSpan())
            : MemoryMarshal.AsBytes(_source.AsSpan());
        MTLRegion whole = MTLRegion.Create2D(0, 0, (int)picture.Width, (int)picture.Height);
        unsafe {
            fixed (byte* start = bytes)
                picture.ReplaceRegion(whole, 0, (nint)start, (nuint)bytes.Length / picture.Height);
        }
    }

    private void RequireShown() {
        IMTLTexture target = DigestValidator.Required(_target);
        Half[] shown = new Half[_source.Length];
        unsafe {
            fixed (Half* start = shown)
                target.GetBytes((nint)start, (nuint)shown.Length * (nuint)sizeof(Half) / target.Height, MTLRegion.Create2D(0, 0, (int)target.Width, (int)target.Height), 0);
        }

        DigestValidator.Require(nameof(Draw), _source.Zip(shown).All(static pair => float.Abs((float)pair.First - (float)pair.Second) < 0.01f));
    }
}
