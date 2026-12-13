using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using BenchmarkDotNet.Attributes;
using Metal;
using MetalPerformanceShaders;
using Rasm.Benchmarking;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Resolution {
    FullHd = 0,
    UltraHd = 1,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class FrameRing : IDisposable {
    private readonly PassEncoder _encoder = PassEncoder.For(MetalFixtures.Device).Run();
    private readonly PixelPass _pass;
    private readonly Func<FrameTextures, Vector4[]> _read;
    private readonly Seq<(FrameTextures Frame, bool Segmented, ulong Digest, Option<Vector4[]> Reference)> _frames;
    private readonly bool _lookahead;
    private Option<(MPSCommandBuffer Command, int Frame)> _pending;
    private int _next;
    private double _end;

    internal FrameRing(PixelPass pass, Seq<FrameTextures> frames, Func<FrameTextures, Vector4[]> read) {
        (_pass, _read) = (pass, read);
        // Populate the cache before recording how the same rotation submits steady-state work.
        _ = frames.Iter(frame => _ = Warmed(frame));
        _frames = (from frame in frames
                   let segmented = Warmed(frame)
                   let pixels = read(frame)
                   select (frame, segmented, MetalFixtures.Digest(pixels),
                       pass is PixelPass.Filtered { Filter: ImageFilter.LocalTone } ? Some(pixels) : Option<Vector4[]>.None)).Strict();
        _lookahead = !_frames.Exists(static frame => frame.Segmented);
        DigestValidator.Require("Metal.Frames.Distinct", _frames.Map(static frame => frame.Digest).Distinct().Count == _frames.Count);
    }

    // --- [SUBMISSION]

    internal MTLCommandBufferStatus Submit() {
        MPSCommandBuffer? ahead = _lookahead ? Encoded() : null;
        MTLCommandBufferStatus retired = Retired();
        (_pending, _next) = (Some((Committed(ahead ?? Encoded()), _next)), (_next + 1) % _frames.Count);
        return retired;
    }

    internal Unit Verify() {
        _ = Retired();
        return _frames.Iter(frame => {
            Vector4[] pixels = _read(frame.Frame);
            ulong actual = MetalFixtures.Digest(pixels);
            _ = frame.Reference.Match(
                Some: reference => RequireTone(reference, pixels),
                None: () => DigestValidator.RequireEqual("Metal.Pass.Repeat", frame.Digest, actual));
        });
    }

    private static void RequireTone(Vector4[] expected, Vector4[] pixels) {
        // Parallel addition of weighted log luminance can change rounding within each tone cell.
        float maximum = expected.Zip(pixels, static (before, after) => {
            Vector3 error = Vector3.Abs(before.AsVector3() - after.AsVector3()) / Vector3.Max(Vector3.One, Vector3.Abs(before.AsVector3()));
            return before.W == after.W ? float.Max(error.X, float.Max(error.Y, error.Z)) : float.PositiveInfinity;
        }).Max();
        DigestValidator.RequireFiniteInRange("Metal.LocalTone.Repeat", maximum, 0d, 1e-5d);
    }

    private MPSCommandBuffer Encoded() => _encoder.Encode(_pass, _frames[_next].Frame).Run();

    private bool Warmed(FrameTextures frame) {
        using MPSCommandBuffer command = _encoder.Encode(_pass, frame).Run();
        bool segmented = Segmented(command);
        Committed(command).WaitUntilCompleted();
        _ = Checked(command);
        return segmented;
    }

    private MTLCommandBufferStatus Retired() {
        (Option<(MPSCommandBuffer Command, int Frame)> held, _pending) = (_pending, None);
        return held.Map(Retire).IfNone(MTLCommandBufferStatus.NotEnqueued);
    }

    private MTLCommandBufferStatus Retire((MPSCommandBuffer Command, int Frame) held) {
        using MPSCommandBuffer command = held.Command;
        command.WaitUntilCompleted();
        DigestValidator.RequireEqual("Metal.Pass.CacheMiss", _frames[held.Frame].Segmented, Segmented(command));
        return Checked(command);
    }

    private MTLCommandBufferStatus Checked(MPSCommandBuffer command) {
        _ = command.Status is MTLCommandBufferStatus.Completed ? unit : throw new InvalidOperationException($"Metal command buffer ended {command.Status}: {command.Error}");
        DigestValidator.RequireFiniteInRange("Metal.Submission.Start", ((CommandStream)command).FirstTimes.Map(static times => times.GpuStart).IfNone(command.GpuStartTime), double.Max(_end, double.Epsilon), command.GpuEndTime);
        _end = command.GpuEndTime;
        return command.Status;
    }

    private static MPSCommandBuffer Committed(MPSCommandBuffer command) {
        command.Commit();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        return command;
    }

    private static bool Segmented(MPSCommandBuffer command) => ((CommandStream)command).FirstTimes.IsSome;

    // --- [RELEASE]

    public void Dispose() {
        _ = _pending.Iter(static held => {
            held.Command.WaitUntilCompleted();
            held.Command.Dispose();
        });
        _pending = None;
        _ = _frames.Iter(static held => System.Array.ForEach<IDisposable>([held.Frame.Read, held.Frame.Write, .. held.Frame.Guides.Values], static texture => texture.Dispose()));
    }
}

public abstract class FramePassBenchmarks : IDisposable {
    private FrameRing? _ring;

    private protected FrameRing Ring => ProceduralFixtures.Required(_ring);

    [Benchmark]
    public MTLCommandBufferStatus Encode() => Ring.Submit();

    [GlobalCleanup]
    public void Verify() {
        try {
            _ = Ring.Verify();
            _ = Verified();
        } finally {
            Dispose();
        }
    }

    private protected void Start(PixelPass pass, Seq<FrameTextures> frames, Func<FrameTextures, Vector4[], bool>? holds = null, [CallerArgumentExpression(nameof(holds))] string label = "")
        => _ring = new FrameRing(pass, frames, MetalFixtures.Oracle(label, holds ?? (static (_, _) => true)));

    private protected virtual Unit Verified() => unit;

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) => (disposing ? Interlocked.Exchange(ref _ring, value: null) : null)?.Dispose();
}

public abstract class CacheBenchmarks : IDisposable {
    private static readonly long s_run = TimeProvider.System.GetTimestamp();

    private Option<(IDisposable Cache, Func<long, long> Probe)> _opened;
    private long _compiled;

    [GlobalSetup]
    public void Prepare() {
        _opened = Some(Opened());
        DigestValidator.Require("Metal.Cache.Warm", LookupCached() > 0L);
    }

    [Benchmark]
    public long CompileCold() => Probed(s_run + ++_compiled);

    [Benchmark]
    public long LookupCached() => Probed(0L);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.Require("Metal.Cache.Repeat", LookupCached() > 0L);
        } finally {
            Dispose();
        }
    }

    private protected abstract (IDisposable Cache, Func<long, long> Probe) Opened();

    private protected T Held<T>() where T : IDisposable => _opened.Map(static opened => (T)opened.Cache).IfNone(static () => throw new InvalidOperationException("Cache benchmark has not been prepared."));

    private long Probed(long key) => _opened.Map(opened => opened.Probe(key)).IfNone(static () => throw new InvalidOperationException("Cache benchmark has not been prepared."));
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _ = _opened.Iter(static opened => opened.Cache.Dispose());
        _opened = None;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MetalFixtures {
    internal static PixelExtent Texel { get; } = PixelExtent.Validated(1, 1).ThrowIfFail();

    internal static IMTLDevice Device
        => Optional(MTLDevice.SystemDefault).ToFin(Error.New("Metal cases need an Apple silicon Metal device.")).ThrowIfFail();

    extension(Resolution size) {
        internal PixelExtent Extent => PixelExtent.Validated(1_920 << (int)size, 1_080 << (int)size).ThrowIfFail();
    }

    // --- [FRAMES]

    internal static Vector4[] Plate(PixelExtent extent, uint seed) => ProceduralFixtures.CreateHdrPlate(extent.Width, extent.Height, seed);

    internal static Seq<FrameTextures> Plates(PixelExtent extent, Seq<uint> seeds, Option<PixelExtent> output = default)
        => seeds.Map(seed => Frame(extent, Plate(extent, seed), output.IfNone(extent))).Strict();

    internal static FrameTextures Frame(PixelExtent extent, ReadOnlySpan<Vector4> pixels, PixelExtent output, FrozenDictionary<GuideRole, IMTLTexture>? guides = null)
        => new(Texture(extent, pixels), Texture(output), guides ?? FrozenDictionary<GuideRole, IMTLTexture>.Empty);

    internal static PixelPass Data(PixelExtent extent, Vector4[] pixels)
        => new PixelPass.Data(new ImageSource.Frame(new PixelFrame(default, extent, extent, block => pixels.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))));

    // --- [TEXTURES]

    internal static unsafe IMTLTexture Texture(PixelExtent extent, ReadOnlySpan<Vector4> pixels = default) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
        (descriptor.StorageMode, descriptor.Usage) = (MTLStorageMode.Shared, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget);
        IMTLTexture texture = Optional(Device.CreateTexture(descriptor)).ToFin(Error.New("Metal refused a frame texture.")).ThrowIfFail();
        fixed (Vector4* start = pixels)
            _ = pixels.IsEmpty ? unit : Replaced(texture, extent, (nint)start);
        return texture;
    }

    internal static unsafe Vector4[] Pixels(IMTLTexture texture) {
        Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>((int)(texture.Width * texture.Height));
        fixed (Vector4* start = pixels)
            texture.GetBytes((nint)start, texture.Width * (nuint)sizeof(Vector4), MTLRegion.Create2D(0, 0, (int)texture.Width, (int)texture.Height), 0);
        return pixels;
    }

    private static unsafe Unit Replaced(IMTLTexture texture, PixelExtent extent, nint pixels) {
        texture.ReplaceRegion(MTLRegion.Create2D(0, 0, extent.Width, extent.Height), 0, pixels, (nuint)extent.Width * (nuint)sizeof(Vector4));
        return unit;
    }

    // --- [ORACLES]

    internal static ulong Digest(ReadOnlySpan<Vector4> pixels) {
        DigestValidator.Require("Metal.Output.Finite", !MemoryMarshal.Cast<Vector4, float>(pixels).ContainsAnyExceptInRange(float.MinValue, float.MaxValue));
        DigestValidator.Require("Metal.Output.NonUniform", pixels is [_] || pixels.ContainsAnyExcept(pixels[0]));
        return DigestValidator.HashSpan(pixels);
    }

    internal static Func<FrameTextures, Vector4[]> Oracle(string label, Func<FrameTextures, Vector4[], bool> holds)
        => frame => Pixels(frame.Write) switch {
            var pixels when holds(frame, pixels) => pixels,
            _ => throw new InvalidDataException($"Anti-mirage invariant violated for '{label}'."),
        };
}
