using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using MetalPerformanceShaders;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;
using Rasm.Testing;

namespace Rasm.Metal.Benchmarks;

[BenchmarkCategory("Metal", CpuCounterDiagnoser.ProcessCounters)]
public abstract class FramePassBenchmarks {
    private EnvIO? _scope;
    private PassEncoder? _encoder;
    private PixelPass? _pass;
    private ImmutableArray<FrameTextures> _frames;
    private ImmutableArray<(ulong Digest, Vector4[] Reference)> _expected;
    private MPSCommandBuffer? _pending;
    private int _next;

    [Params(1, 2)]
    public int Scale { get; init; }

    private protected PixelExtent Extent { get; private set; } = PixelExtent.Reference;
    private protected virtual PixelExtent Output => Extent;
    private protected abstract PixelPass Pass { get; }

    private protected virtual FramePixels Source(uint seed)
        => new PixelFrame(default, Extent, Extent, new PixelContent.Colors(AlphaConvention.Straight), PixelSamples.Fill(PlateFixtures.CreateHdrPlate(Extent.Width, Extent.Height, seed)));

    [GlobalSetup]
    public void Prepare() {
        Extent = PixelExtent.Validated(PixelExtent.Reference.Width * Scale, PixelExtent.Reference.Height * Scale).ThrowIfFail();
        _pass = Pass;
        EnvIO scope = _scope = EnvIO.New();
        try {
            IMTLDevice device = MTLDevice.SystemDefault ?? throw new PlatformNotSupportedException(nameof(MTLDevice.SystemDefault));
            PassEncoder encoder = _encoder = use(PassEncoder.For(device)).Run(scope);
            IMTLTexture Upload(PixelFrame frame) => use(IO.lift(() => encoder.Textures.Uploaded(frame))).Run(scope);

            _frames = [.. Enumerable.Range(0, _pass is PixelPass.Denoised ? 3 : 2).Select(index => {
                FramePixels source = Source(DeterministicLcg.DefaultSeed + (uint)index);
                using MTLTextureDescriptor destination = TexturePool.Described(Output, 1, MTLStorageMode.Shared);
                return new FrameTextures(
                    Upload(source.Frame.IfNone(static () => throw new InvalidOperationException(nameof(FramePixels.Frame)))),
                    use(IO.lift(() => encoder.Textures.Allocated(destination))).Run(scope),
                    source.Guides.ToSeq().ToFrozenDictionary(static guide => guide.Key, guide => Upload(guide.Value)));
            })];
            _ = toSeq(_frames).Iter(_ => ignore(RenderFrame()));
            _ = Retire(null);
            _expected = [.. _frames.Select(frame => {
                Vector4[] pixels = Pixels(frame.Write);
                RequireResult(frame, pixels);
                return (PlateFixtures.HashPixels(nameof(RenderFrame), pixels), _pass is PixelPass.Filtered { Filter: ImageFilter.LocalTone } ? pixels : System.Array.Empty<Vector4>());
            })];
            DigestValidator.RequireEqual(nameof(RenderFrame), _frames.Length, _expected.DistinctBy(static frame => frame.Digest).Count());
        } catch {
            using EnvIO released = scope;
            _ = Retire(null);
            throw;
        }
    }

    [Benchmark]
    public MTLCommandBufferStatus RenderFrame() {
        MPSCommandBuffer command = DigestValidator.Required(_encoder).Encode(DigestValidator.Required(_pass), _frames[_next]).Run();
        command.Commit();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        _next = (_next + 1) % _frames.Length;
        return Retire(command);
    }

    private MTLCommandBufferStatus Retire(MPSCommandBuffer? submitted) {
        using MPSCommandBuffer? completed = Interlocked.Exchange(ref _pending, submitted);
        completed?.WaitUntilCompleted();
        return completed switch {
            null => MTLCommandBufferStatus.NotEnqueued,
            { Status: MTLCommandBufferStatus.Completed } => completed.Status,
            _ => throw new InvalidOperationException($"Metal command buffer ended {completed.Status} with {completed.Error}"),
        };
    }

    [GlobalCleanup]
    public void Verify() {
        using EnvIO released = DigestValidator.Required(_scope);
        _ = Retire(null);
        _ = toSeq(_frames.Index()).Iter(entry => {
            Vector4[] pixels = Pixels(entry.Item.Write);
            (ulong digest, Vector4[] reference) = _expected[entry.Index];
            ulong actual = PlateFixtures.HashPixels(nameof(RenderFrame), pixels);
            DigestValidator.Require(nameof(RenderFrame), reference.Length is 0 ? actual == digest : reference.Zip(pixels, static (before, after) => {
                Vector3 error = Vector3.Abs(before.AsVector3() - after.AsVector3()) / Vector3.Max(Vector3.One, Vector3.Abs(before.AsVector3()));
                return before.W == after.W && float.Max(error.X, float.Max(error.Y, error.Z)) <= 1e-5f;
            }).All(static close => close));
        });
    }

    private protected virtual void RequireResult(FrameTextures frame, Vector4[] pixels)
        => DigestValidator.Require(nameof(RenderFrame), !pixels.AsSpan().SequenceEqual(Pixels(frame.Read)));

    private protected static unsafe Vector4[] Pixels(IMTLTexture texture) {
        Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>((int)(texture.Width * texture.Height));
        fixed (Vector4* start = pixels)
            texture.GetBytes((nint)start, texture.Width * (nuint)sizeof(Vector4), MTLRegion.Create2D(0, 0, (int)texture.Width, (int)texture.Height), 0);
        return pixels;
    }
}
