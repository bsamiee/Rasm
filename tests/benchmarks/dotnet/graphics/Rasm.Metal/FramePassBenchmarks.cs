using System.Diagnostics;
using System.Numerics;
using BenchmarkDotNet.Attributes;
using Metal;
using Rasm.Benchmarking;
using Rasm.Editing.Values;
using Rasm.Graphics.Benchmarks;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Pictures;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Benchmarks;

// --- [BENCHMARKS] ----------------------------------------------------------------------

public abstract class RendererBenchmarks : MetalBenchmarks<MetalRenderer> {
    protected sealed override IO<MetalRenderer> Open => MetalRenderer.Default;

    private protected static T[] ReadPixels<T>(IMTLTexture texture, int lanes = 1) where T : unmanaged {
        nuint row = texture.Width * (nuint)lanes;
        T[] pixels = GC.AllocateUninitializedArray<T>(checked((int)(row * texture.Height)));
        unsafe {
            fixed (T* start = pixels)
                texture.GetBytes((nint)start, row * (nuint)sizeof(T), MTLRegion.Create2D(0, 0, (int)texture.Width, (int)texture.Height), 0);
        }

        return pixels;
    }
}

[BenchmarkCategory("Metal", CpuCounterDiagnoser.ProcessCounters)]
public abstract class FramePassBenchmarks : RendererBenchmarks {
    private protected sealed record Pass(Picture Root, int ExpectedStages, Option<Picture> Equivalent = default) {
        internal PixelExtent Output { get; init; } = Extent;
        internal Reading<Unit> Readings { get; init; } = Reading.Pure(unit).As();
        internal bool ReusesSource { get; init; }
        internal bool Approximate { get; init; }
    }

    private sealed record Frame(Pass Pass, FrameTextures Textures) {
        internal ulong Digest { get; init; }
        internal Option<Vector4[]> Reference { get; init; }
    }

    private const int RingDepth = 3;

    private protected static PixelExtent Extent { get; } = Plates.Extent(PictureSize.FullHd);

    private ImmutableArray<Frame> _frames;
    private ITimer? _watch;
    private TimeSpan _patience;
    private Submission? _pending;
    private int _next;

    internal static Reading<Unit> LiveReadings(Picture root) => (
            root.Read(new Measurement.Luminance(FrameStatistic.MeanColor) { Working = Gamut.Acescg }),
            root.Read(new Measurement.Percentiles(Fraction.Create(0.01f), Fraction.Create(0.99f)) { Working = Gamut.Acescg }),
            root.Read(new Measurement.Clipping(new LevelRange(0.01f, 0.99f))),
            root.Read(new Measurement.Histogram(HistogramScale.Highlights(binsPerStop: 16, topStop: 8).ThrowIfFail()) { Working = Gamut.Acescg }))
        .Apply(static (_, _, _, _) => unit).As();

    private protected abstract Pass PassAt(int slot);

    private protected virtual FramePixels Source(int seed) => Plates.Hdr(Extent, new PixelContent.Colors(AlphaConvention.Straight), seed);

    protected override void Begin() {
        EnvIO scope = Scope;
        MetalRenderer renderer = Resource;
        BenchHost.Metal host = Host;
        _patience = host.CompletionTimeout;
        _watch = use(() => host.Clock.CreateTimer(static _ => {
            Console.Error.WriteLine("The GPU kept a benchmark waiting past its patience, and the run ends before it sends more work.");
            using Process current = Process.GetCurrentProcess();
            current.Kill();
        }, state: null, Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan)).Run(scope);
        TextureLease Upload(PixelFrame frame) => use(IO.lift(() => renderer.Textures.Leased(frame))).Run(scope);
        TextureLease AllocateTarget(Pass pass)
            => use(IO.lift(() => renderer.Textures.Leased(pass.Output, 4, TargetKind.Written, MTLStorageMode.Shared))).Run(scope);

        Frame Prepared(int seed, FrameTextures? first = null) {
            Pass pass = PassAt(seed);
            if (pass.ReusesSource && first is not null)
                return new(pass, first with { Write = AllocateTarget(pass) });

            FramePixels source = Source(seed);
            PixelFrame frame = source.Frame.IfNone(static () => throw new InvalidOperationException(nameof(FramePixels.Frame)));
            return new(pass, new FrameTextures(Upload(frame), AllocateTarget(pass),
                source.Guides.AsIterable().ToFrozenDictionary(static guide => guide.Key, guide => (FrameTexture)Upload(guide.Value))));
        }

        Frame first = Prepared(seed: 0);
        _frames = [first, .. Enumerable.Range(1, RingDepth - 1).Select(index => Prepared(index, first.Textures))];

        try {
            _ = toSeq(_frames).Iter(_ => ignore(SubmitNextFrame()));
        } finally {
            _ = Retire(submitted: null);
        }

        int observedStages = 0;
        using ActivityListener listener = new() {
            ShouldListenTo = static source => source.Name is MetalRenderer.InstrumentationName,
            Sample = static (ref _) => ActivitySamplingResult.AllData,
            ActivityStopped = activity => Volatile.Write(ref observedStages, (int?)activity.GetTagItem("metal.stages") ?? 0),
        };
        ActivitySource.AddActivityListener(listener);

        _frames = [.. _frames.Select(frame => {
            (Pass pass, FrameTextures textures) = frame;
            using Submission submission = renderer.Submit(pass.Root, textures, pass.Readings.Reads).Run();
            _ = Finished(submission);
            MetalGpuDiagnoser.ExpectCommandBuffers();
            DigestValidator.RequireEqual(nameof(pass.ExpectedStages), pass.ExpectedStages, Volatile.Read(ref observedStages));
            DigestValidator.Require(nameof(pass.Readings), submission.Measured(pass.Readings).RunSafe().IsSucc);
            Vector4[] pixels = ReadPixels<Vector4>(textures.Write.Texture);
            RequireResult(ReadPixels<Vector4>(textures.Read.Texture), pixels);
            _ = pass.Equivalent.Iter(reference => {
                FrameTextures twin = textures with { Write = AllocateTarget(pass) };
                using Submission check = renderer.Submit(reference, twin).Run();
                _ = Finished(check);
                MetalGpuDiagnoser.ExpectCommandBuffers();
                Vector4[] expected = ReadPixels<Vector4>(twin.Write.Texture);
                DigestValidator.Require(nameof(pass.Equivalent), pixels.AsSpan().SequenceEqual(expected));
            });
            return frame with { Digest = Plates.Digest(nameof(SubmitNextFrame), pixels), Reference = pass.Approximate ? Some(pixels) : None };
        })];
        DigestValidator.RequireEqual(nameof(SubmitNextFrame), _frames.Length, _frames.DistinctBy(static frame => frame.Digest).Count());
    }

    // --- [SUBMISSION]

    private protected Unit SubmitNextFrame() {
        (Pass pass, FrameTextures textures) = _frames[_next];
        Submission submission = Resource.Submit(pass.Root, textures, pass.Readings.Reads).Run();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        _next = (_next + 1) % _frames.Length;
        return Retire(submission);
    }

    private Unit Retire(Submission? submitted) {
        using Submission? completed = Interlocked.Exchange(ref _pending, submitted);
        return Optional(completed).Iter(submission => ignore(Finished(submission)));
    }

    private Unit Finished(Submission submission) {
        ITimer watch = DigestValidator.Required(_watch);
        _ = watch.Change(_patience, Timeout.InfiniteTimeSpan);
        try {
            return submission.Completed.Run();
        } finally {
            _ = watch.Change(Timeout.InfiniteTimeSpan, Timeout.InfiniteTimeSpan);
        }
    }

    // --- [VERIFICATION]

    private protected virtual void RequireResult(Vector4[] source, Vector4[] pixels) => DigestValidator.Require(nameof(SubmitNextFrame), !pixels.AsSpan().SequenceEqual(source));

    protected override void Verify() {
        _ = Retire(submitted: null);
        _ = toSeq(_frames).Iter(frame => {
            Vector4[] pixels = ReadPixels<Vector4>(frame.Textures.Write.Texture);
            ulong actual = Plates.Digest(nameof(SubmitNextFrame), pixels);
            DigestValidator.Require(nameof(SubmitNextFrame), frame.Reference.Match(
                Some: before => before.Zip(pixels, static (prior, current) => {
                    Vector3 error = Vector3.Abs(prior.AsVector3() - current.AsVector3()) / Vector3.Max(Vector3.One, Vector3.Abs(prior.AsVector3()));
                    return prior.W == current.W && float.Max(error.X, float.Max(error.Y, error.Z)) <= 1e-5f;
                }).All(static close => close),
                None: () => actual == frame.Digest));
        });
    }
}
