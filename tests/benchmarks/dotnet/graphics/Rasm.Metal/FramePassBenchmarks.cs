using System.Diagnostics;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using MetalPerformanceShaders;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory("Metal", CpuCounterDiagnoser.ProcessCounters)]
public abstract class FramePassBenchmarks {
    private const int RingDepth = 3;
    private static readonly TimeSpan s_patience = TimeSpan.FromSeconds(8);
    private readonly ITimer _watch = TimeProvider.System.CreateTimer(static _ => {
        Console.Error.WriteLine("The GPU kept a benchmark waiting past its patience, and the run ends before it sends more work.");
        using Process current = Process.GetCurrentProcess();
        current.Kill();
    }, state: null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);

    private EnvIO? _scope;

    private MetalRenderer? _renderer;
    private Seq<Picture.Measured> _readings;

    private ImmutableArray<(Picture Pass, FrameTextures Textures)> _frames;
    private ImmutableArray<(ulong Digest, Option<ImmutableArray<Vector4>> Reference)> _expected;

    private MPSCommandBuffer? _pending;
    private int _next;

    private protected PixelExtent Extent { get; private set; } = PixelExtent.Reference;
    private protected virtual PixelExtent Output => Extent;
    private protected virtual Seq<Picture.Measured> Readings => [];
    private protected virtual bool ReusesSource => false;
    private protected virtual bool Approximate => false;
    private protected abstract int ExpectedStages { get; }
    private protected virtual Option<Picture> Equivalent(int slot) => None;
    private protected abstract Picture PassAt(int slot);

    private protected virtual FramePixels Source(uint seed) => Plates.Hdr(Extent, new PixelContent.Colors(AlphaConvention.Straight), seed);

    // --- [LIFECYCLE]

    [GlobalSetup]
    public void Prepare() {
        Extent = Plates.Extent(PictureSize.FullHd);
        _readings = Readings;
        EnvIO scope = EnvIO.New(token: CancellationToken.None);
        _scope = scope;
        try {
            IMTLDevice device = MTLDevice.SystemDefault ?? throw new PlatformNotSupportedException(nameof(MTLDevice.SystemDefault));
            MetalRenderer renderer = use(MetalRenderer.For(device)).Run(scope);
            _renderer = renderer;
            IMTLTexture Upload(PixelFrame frame) => use(IO.lift(() => renderer.Textures.Leased(frame))).Run(scope).Texture;
            IMTLTexture AllocateTarget()
                => use(IO.lift(() => renderer.Textures.Leased(Output, 4, TargetKind.Written, MTLStorageMode.Shared))).Run(scope).Texture;

            FrameTextures PreparedSource(uint seed) {
                FramePixels source = Source(seed);
                PixelFrame frame = source.Frame.IfNone(static () => throw new InvalidOperationException(nameof(FramePixels.Frame)));
                return new FrameTextures(Upload(frame), AllocateTarget(),
                    source.Guides.AsIterable().ToFrozenDictionary(static guide => guide.Key, guide => Upload(guide.Value))) {
                    Content = TexturePool.Digest(frame),
                    GuideContents = source.Guides.AsIterable().ToFrozenDictionary(static guide => guide.Key, static guide => TexturePool.Digest(guide.Value)),
                };
            }

            FrameTextures first = PreparedSource(DeterministicLcg.DefaultSeed);
            _frames = [.. Enumerable.Range(0, RingDepth).Select(index => (PassAt(index), index is 0 ? first
                : ReusesSource ? first with { Write = AllocateTarget() } : PreparedSource(DeterministicLcg.DefaultSeed + (uint)index)))];

            _ = toSeq(_frames).Iter(_ => ignore(SubmitNextFrame()));
            _ = Retire(submitted: null);

            int observedStages = 0;
            using ActivityListener listener = new() {
                ShouldListenTo = static source => source.Name is MetalRenderer.InstrumentationName,
                Sample = static (ref _) => ActivitySamplingResult.AllData,
                ActivityStopped = activity => Volatile.Write(ref observedStages, (int?)activity.GetTagItem("metal.stages") ?? 0),
            };
            ActivitySource.AddActivityListener(listener);

            _expected = [.. Enumerable.Range(0, RingDepth).Select(slot => {
                (Picture pass, FrameTextures textures) = _frames[slot];
                using MPSCommandBuffer buffer = renderer.Encode(pass, textures, readings: _readings).Run();
                _ = Finished(buffer);
                MetalGpuDiagnoser.ExpectCommandBuffers();
                DigestValidator.RequireEqual(nameof(ExpectedStages), ExpectedStages, Volatile.Read(ref observedStages));
                DigestValidator.Require(nameof(Readings), _readings.IsEmpty || MetalRenderer.Measured(buffer).ThrowIfFail().Count == _readings.Count);
                Vector4[] pixels = ReadPixels(textures.Write);
                RequireResult(textures, pixels);
                _ = Equivalent(slot).Iter(reference => {
                    FrameTextures twin = textures with { Write = AllocateTarget() };
                    using MPSCommandBuffer check = renderer.Encode(reference, twin).Run();
                    _ = Finished(check);
                    MetalGpuDiagnoser.ExpectCommandBuffers();
                    Vector4[] expected = ReadPixels(twin.Write);
                    DigestValidator.Require(nameof(Equivalent), pixels.AsSpan().SequenceEqual(expected));
                });
                return (Plates.Digest(nameof(SubmitNextFrame), pixels), Approximate ? Some<ImmutableArray<Vector4>>([.. pixels]) : None);
            })];
            DigestValidator.RequireEqual(nameof(SubmitNextFrame), _frames.Length, _expected.DistinctBy(static frame => frame.Digest).Count());
        } catch {
            using EnvIO released = scope;
            _ = Retire(submitted: null);
            throw;
        }
    }

    private protected MTLCommandBufferStatus SubmitNextFrame() {
        (Picture pass, FrameTextures textures) = _frames[_next];
        MPSCommandBuffer command = DigestValidator.Required(_renderer).Encode(pass, textures, readings: _readings).Run();
        command.Commit();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        _next = (_next + 1) % _frames.Length;
        return Retire(command);
    }

    private MTLCommandBufferStatus Retire(MPSCommandBuffer? submitted) {
        using MPSCommandBuffer? completed = Interlocked.Exchange(ref _pending, submitted);
        return Optional(completed).Match(
            Some: Finished,
            None: static () => MTLCommandBufferStatus.NotEnqueued);
    }

    private MTLCommandBufferStatus Finished(MPSCommandBuffer command) {
        _ = _watch.Change(s_patience, Timeout.InfiniteTimeSpan);
        try {
            return MetalRenderer.Completed(command).Map(_ => command.Status).Run();
        } finally {
            _ = _watch.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        }
    }

    [GlobalCleanup]
    public void Verify() {
        using EnvIO released = DigestValidator.Required(_scope);
        _ = Retire(submitted: null);
        _watch.Dispose();
        _ = toSeq(_frames.Index()).Iter(entry => {
            Vector4[] pixels = ReadPixels(entry.Item.Textures.Write);
            (ulong digest, Option<ImmutableArray<Vector4>> reference) = _expected[entry.Index];
            ulong actual = Plates.Digest(nameof(SubmitNextFrame), pixels);
            DigestValidator.Require(nameof(SubmitNextFrame), reference.Match(
                Some: before => before.Zip(pixels, static (prior, current) => {
                    Vector3 error = Vector3.Abs(prior.AsVector3() - current.AsVector3()) / Vector3.Max(Vector3.One, Vector3.Abs(prior.AsVector3()));
                    return prior.W == current.W && float.Max(error.X, float.Max(error.Y, error.Z)) <= 1e-5f;
                }).All(static close => close),
                None: () => actual == digest));
        });
    }

    // --- [VERIFICATION]

    private protected virtual void RequireResult(FrameTextures frame, Vector4[] pixels) => DigestValidator.Require(nameof(SubmitNextFrame), !pixels.AsSpan().SequenceEqual(ReadPixels(frame.Read)));

    private protected static Vector4[] ReadPixels(IMTLTexture texture) {
        Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>(checked((int)(texture.Width * texture.Height)));
        fixed (Vector4* start = pixels)
            texture.GetBytes((nint)start, texture.Width * (nuint)sizeof(Vector4), MTLRegion.Create2D(0, 0, (int)texture.Width, (int)texture.Height), 0);
        return pixels;
    }
}
