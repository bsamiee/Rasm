using System.Diagnostics;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using MetalPerformanceShaders;
using Rasm.Benchmarking;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Benchmarks;

// --- [SERVICES] ------------------------------------------------------------------------

[BenchmarkCategory("Metal", CpuCounterDiagnoser.ProcessCounters)]
public abstract class FramePassBenchmarks {

    // --- [PARAMETERS]

    [ParamsAllValues]
    public PictureSize Size { get; init; }

    private protected PixelExtent Extent { get; private set; } = PixelExtent.Reference;
    private protected virtual PixelExtent Output => Extent;
    private protected virtual MTLPixelFormat TargetFormat => MTLPixelFormat.RGBA32Float;
    private protected virtual Seq<PixelPass.Measured> Readings => [];
    private protected virtual bool ReusesSource => false;
    private protected virtual bool Approximate => false;
    private protected abstract int ExpectedStages { get; }
    private protected virtual Option<PixelPass> Equivalent(int slot) => None;
    private protected abstract PixelPass PassAt(int slot);

    private protected virtual FramePixels Source(uint seed) => Plates.Frame(Extent, new PixelContent.Colors(AlphaConvention.Straight), seed);

    // --- [LIFECYCLE]

    private const int RingDepth = 3;

    private EnvIO? _scope;
    private PassEncoder? _encoder;
    private ImmutableArray<PixelPass> _passes;
    private Seq<PixelPass.Measured> _readings;
    private ImmutableArray<FrameTextures> _frames;
    private ImmutableArray<(ulong Digest, Option<ImmutableArray<Vector4>> Reference)> _expected;
    private MPSCommandBuffer? _pending;
    private int _next;

    [GlobalSetup]
    public void Prepare() {
        Extent = Plates.Extent(Size);
        _passes = [.. Enumerable.Range(0, RingDepth).Select(PassAt)];
        _readings = Readings;
        EnvIO scope = EnvIO.New(token: CancellationToken.None);
        _scope = scope;
        try {
            IMTLDevice device = MTLDevice.SystemDefault ?? throw new PlatformNotSupportedException(nameof(MTLDevice.SystemDefault));
            PassEncoder encoder = use(PassEncoder.For(device)).Run(scope);
            _encoder = encoder;
            IMTLTexture Upload(PixelFrame frame) => use(IO.lift(() => encoder.Textures.Uploaded(frame))).Run(scope);
            IMTLTexture AllocateTarget(MTLPixelFormat format) {
                using MTLTextureDescriptor destination = TexturePool.Described(Output, 1, MTLStorageMode.Shared);
                destination.PixelFormat = format;
                return use(IO.lift(() => encoder.Textures.Allocated(destination))).Run(scope);
            }

            (IMTLTexture Read, UInt128 Digest, FrozenDictionary<GuideRole, IMTLTexture> Guides, FrozenDictionary<GuideRole, UInt128> GuideDigests) PreparedSource(uint seed) {
                FramePixels source = Source(seed);
                PixelFrame frame = source.Frame.IfNone(static () => throw new InvalidOperationException(nameof(FramePixels.Frame)));
                return (
                    Upload(frame),
                    TexturePool.Digest(frame),
                    source.Guides.AsIterable().ToFrozenDictionary(static guide => guide.Key, guide => Upload(guide.Value)),
                    source.Guides.AsIterable().ToFrozenDictionary(static guide => guide.Key, static guide => TexturePool.Digest(guide.Value)));
            }

            Option<(IMTLTexture Read, UInt128 Digest, FrozenDictionary<GuideRole, IMTLTexture> Guides, FrozenDictionary<GuideRole, UInt128> GuideDigests)> shared =
                ReusesSource ? Some(PreparedSource(DeterministicLcg.DefaultSeed)) : None;
            _frames = [.. Enumerable.Range(0, RingDepth).Select(index => {
                (IMTLTexture read, UInt128 digest, FrozenDictionary<GuideRole, IMTLTexture> guides, FrozenDictionary<GuideRole, UInt128> guideDigests) =
                    shared.IfNone(() => PreparedSource(DeterministicLcg.DefaultSeed + (uint)index));
                return new FrameTextures(read, AllocateTarget(TargetFormat), guides) { Content = digest, GuideContents = guideDigests };
            })];

            _ = toSeq(_frames).Iter(_ => ignore(SubmitNextFrame()));
            _ = Retire(submitted: null);

            int observedStages = 0;
            using ActivityListener listener = new() {
                ShouldListenTo = static source => source.Name is PassEncoder.InstrumentationName,
                Sample = static (ref _) => ActivitySamplingResult.AllData,
                ActivityStopped = activity => Volatile.Write(ref observedStages, (int?)activity.GetTagItem("metal.stages") ?? 0),
            };
            ActivitySource.AddActivityListener(listener);

            _expected = [.. Enumerable.Range(0, RingDepth).Select(slot => {
                using MPSCommandBuffer buffer = encoder.Encode(_passes[slot], _frames[slot], readings: _readings).Run();
                PassEncoder.Completed(buffer).Run();
                MetalGpuDiagnoser.ExpectCommandBuffers();
                DigestValidator.RequireEqual(nameof(ExpectedStages), ExpectedStages, Volatile.Read(ref observedStages));
                DigestValidator.Require(nameof(Readings), _readings.IsEmpty || PassEncoder.Measured(buffer).ThrowIfFail().Count == _readings.Count);
                Vector4[] pixels = ReadPixels(_frames[slot].Write);
                RequireResult(_frames[slot], pixels);
                _ = Equivalent(slot).Iter(reference => {
                    FrameTextures twin = _frames[slot] with { Write = AllocateTarget(MTLPixelFormat.RGBA32Float) };
                    using MPSCommandBuffer check = encoder.Encode(reference, twin).Run();
                    PassEncoder.Completed(check).Run();
                    MetalGpuDiagnoser.ExpectCommandBuffers();
                    Vector4[] expected = ReadPixels(twin.Write);
                    DigestValidator.Require(nameof(Equivalent), TargetFormat is MTLPixelFormat.RGBA16Float
                        ? Enumerable.Range(0, pixels.Length).All(index => {
                            Vector4 value = expected[index];
                            return pixels[index] == new Vector4((float)(Half)value.X, (float)(Half)value.Y, (float)(Half)value.Z, (float)(Half)value.W);
                        })
                        : pixels.AsSpan().SequenceEqual(expected));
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
        MPSCommandBuffer command = DigestValidator.Required(_encoder).Encode(_passes[_next], _frames[_next], readings: _readings).Run();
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
            _ => throw new InvalidOperationException($"Metal command buffer ended {completed.Status}: {completed.Error?.LocalizedDescription}"),
        };
    }

    [GlobalCleanup]
    public void Verify() {
        using EnvIO released = DigestValidator.Required(_scope);
        _ = Retire(submitted: null);
        _ = toSeq(_frames.Index()).Iter(entry => {
            Vector4[] pixels = ReadPixels(entry.Item.Write);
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
        int count = checked((int)(texture.Width * texture.Height));
        return texture.PixelFormat switch {
            MTLPixelFormat.RGBA16Float => ReadHalf(texture, count),
            _ => ReadFloat(texture, count),
        };

        static Vector4[] ReadFloat(IMTLTexture source, int total) {
            Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>(total);
            fixed (Vector4* start = pixels)
                source.GetBytes((nint)start, source.Width * (nuint)sizeof(Vector4), MTLRegion.Create2D(0, 0, (int)source.Width, (int)source.Height), 0);
            return pixels;
        }

        static Vector4[] ReadHalf(IMTLTexture source, int total) {
            Half[] raw = GC.AllocateUninitializedArray<Half>(checked(total * 4));
            fixed (Half* start = raw)
                source.GetBytes((nint)start, source.Width * (nuint)(4 * sizeof(Half)), MTLRegion.Create2D(0, 0, (int)source.Width, (int)source.Height), 0);
            return [
                .. Enumerable.Range(0, total).Select(index => new Vector4((float)raw[4 * index], (float)raw[4 * index + 1], (float)raw[4 * index + 2], (float)raw[4 * index + 3])),
            ];
        }
    }
}
