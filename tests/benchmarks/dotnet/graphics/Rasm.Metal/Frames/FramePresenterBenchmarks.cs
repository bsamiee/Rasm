using System.Diagnostics.Metrics;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks.Frames;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("FramePresenter", "Metal", CpuCounterDiagnoser.ProcessCounters)]
public class FramePresenterBenchmarks : RendererBenchmarks {
    private static readonly Meter s_metrics = new(nameof(FramePresenterBenchmarks));
    private static readonly Histogram<double> s_gpuDuration = s_metrics.CreateHistogram<double>("metal.gpu.duration", "s");
    private static readonly Histogram<double> s_scheduleDuration = s_metrics.CreateHistogram<double>("metal.schedule.duration", "s");

    private IMTLTexture? _picture;
    private IMTLTexture? _target;
    private Half[] _source = [];

    [Params(MTLPixelFormat.RGBA16Float, MTLPixelFormat.RGBA32Float)]
    public MTLPixelFormat Format { get; init; }

    // --- [LIFECYCLE]

    protected override void Begin() {
        PixelExtent extent = Plates.Extent(PictureSize.Delivery4K);
        _source = GC.AllocateUninitializedArray<Half>(extent.Width * extent.Height * PixelSamples.Channels);
        for (int at = 0; at < extent.Width * extent.Height; at++) {
            (int y, int x) = int.DivRem(at, extent.Width);
            int offset = at * PixelSamples.Channels;
            (_source[offset], _source[offset + 1], _source[offset + 2], _source[offset + 3]) = ((Half)(x % 256 / 256f), (Half)(y % 256 / 256f), (Half)0.25f, Half.One);
        }

        _picture = Allocated(Format, MTLTextureUsage.ShaderRead);
        Fill(_picture);
        _target = Allocated(MTLPixelFormat.RGBA16Float, MTLTextureUsage.RenderTarget);
        _ = Draw();
        Verify();

        IMTLTexture Allocated(MTLPixelFormat format, MTLTextureUsage usage) {
            using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(format, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
            (descriptor.StorageMode, descriptor.Usage) = (MTLStorageMode.Shared, usage);
            return use(() => Resource.Device.CreateTexture(descriptor) ?? throw new InvalidOperationException(nameof(IMTLDevice.CreateTexture))).Run(Scope);
        }
    }

    [Benchmark]
    public Unit Draw() {
        MetalRenderer renderer = Resource;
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

    protected override void Verify() {
        _ = DigestValidator.Required(_picture);
        Half[] shown = ReadPixels<Half>(DigestValidator.Required(_target), PixelSamples.Channels);
        DigestValidator.Require(nameof(Draw), _source.Zip(shown).All(static pair => float.Abs((float)pair.First - (float)pair.Second) < 0.01f));
    }
}
