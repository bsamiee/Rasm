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
    private readonly Seq<(FrameTextures Frame, ulong Digest, Option<Vector4[]> Reference)> _frames;
    private MPSCommandBuffer? _pending;
    private int _next;
    private double _end;

    internal FrameRing(PixelPass pass, Seq<FrameTextures> frames, Func<FrameTextures, Vector4[]> read) {
        (_pass, _read) = (pass, read);
        _ = frames.Iter(Warm);
        _frames = frames.Map(frame => {
            Warm(frame);
            Vector4[] pixels = read(frame);
            return (frame, MetalFixtures.Digest(pixels), pass is PixelPass.Filtered { Filter: ImageFilter.LocalTone } ? Some(pixels) : Option<Vector4[]>.None);
        }).Strict();
        DigestValidator.Require("Metal.Frames.Distinct", _frames.Map(static frame => frame.Digest).Distinct().Count == _frames.Count);
    }

    // --- [SUBMISSION]

    internal MTLCommandBufferStatus Submit() {
        MPSCommandBuffer command = Committed(_encoder.Encode(_pass, _frames[_next].Frame).Run());
        MTLCommandBufferStatus retired = Retired(command);
        _next = (_next + 1) % _frames.Count;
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
        float maximum = expected.Zip(pixels, static (before, after) => {
            Vector3 error = Vector3.Abs(before.AsVector3() - after.AsVector3()) / Vector3.Max(Vector3.One, Vector3.Abs(before.AsVector3()));
            return before.W == after.W ? float.Max(error.X, float.Max(error.Y, error.Z)) : float.PositiveInfinity;
        }).Max();
        DigestValidator.RequireFiniteInRange("Metal.LocalTone.Repeat", maximum, 0d, 1e-5d);
    }

    private void Warm(FrameTextures frame) {
        using MPSCommandBuffer command = _encoder.Encode(_pass, frame).Run();
        Committed(command).WaitUntilCompleted();
        _ = Checked(command);
    }

    private MTLCommandBufferStatus Retired(MPSCommandBuffer? next = null)
        => Optional(Interlocked.Exchange(ref _pending, next)).Map(command => {
            using (command) {
                command.WaitUntilCompleted();
                return Checked(command);
            }
        }).IfNone(MTLCommandBufferStatus.NotEnqueued);

    private MTLCommandBufferStatus Checked(MPSCommandBuffer command) {
        _ = command.Status is MTLCommandBufferStatus.Completed ? unit : throw new InvalidOperationException($"Metal command buffer ended {command.Status}: {command.Error}");
        DigestValidator.RequireFiniteInRange("Metal.Submission.Start", command.GpuStartTime, double.Max(_end, double.Epsilon), command.GpuEndTime);
        _end = command.GpuEndTime;
        return command.Status;
    }

    private static MPSCommandBuffer Committed(MPSCommandBuffer command) {
        command.Commit();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        return command;
    }

    // --- [RELEASE]

    public void Dispose() {
        _ = Retired();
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
            _ = Optional(_ring).Iter(static ring => ring.Verify());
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
    private FrameTextures? _frame;
    private PixelPass? _pass;
    private ulong _expected;

    [ParamsAllValues]
    public Resolution Size { get; init; }

    private protected abstract PixelPass Transform(PixelPass input);

    [GlobalSetup]
    public void Prepare() {
        _frame = MetalFixtures.Frame(Size.Extent, MetalFixtures.Plate(Size.Extent, 273u), Size.Extent);
        _pass = Transform(new PixelPass.Frame());
        _ = LookupCached();
        _expected = MetalFixtures.Digest(MetalFixtures.Pixels(_frame.Write));
        _ = CompileCold();
        RequireOutput();
    }

    [Benchmark]
    public MTLCommandBufferStatus CompileCold() {
        using PassEncoder encoder = PassEncoder.For(MetalFixtures.Device).Run();
        return Submitted(encoder, ProceduralFixtures.Required(_pass));
    }

    [Benchmark]
    public MTLCommandBufferStatus LookupCached() => Submitted(PassEncoder.For(MetalFixtures.Device).Run(), ProceduralFixtures.Required(_pass));

    private protected MTLCommandBufferStatus Submitted(PassEncoder encoder, PixelPass pass) {
        using MPSCommandBuffer command = encoder.Encode(pass, ProceduralFixtures.Required(_frame)).Run();
        command.Commit();
        MetalGpuDiagnoser.ExpectCommandBuffers();
        command.WaitUntilCompleted();
        DigestValidator.Require(nameof(Submitted), command.Status is MTLCommandBufferStatus.Completed);
        return command.Status;
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            _ = LookupCached();
            RequireOutput();
        } finally {
            Dispose();
        }
    }

    private void RequireOutput()
        => DigestValidator.RequireEqual(nameof(LookupCached), _expected, MetalFixtures.Digest(MetalFixtures.Pixels(ProceduralFixtures.Required(_frame).Write)));

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing)
        => Optional(Interlocked.Exchange(ref _frame, value: null)).Iter(static frame => {
            frame.Read.Dispose();
            frame.Write.Dispose();
        });
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MetalFixtures {
    private static readonly FrozenDictionary<Resolution, PixelExtent> s_extents =
        Enum.GetValues<Resolution>().ToFrozenDictionary(static size => size, static size => PixelExtent.Validated(1_920 << (int)size, 1_080 << (int)size).ThrowIfFail());

    internal static PixelExtent Texel { get; } = PixelExtent.Validated(1, 1).ThrowIfFail();

    internal static IMTLDevice Device => Optional(MTLDevice.SystemDefault).ToFin(Error.New("Metal cases need an Apple silicon Metal device.")).ThrowIfFail();

    extension(Resolution size) {
        internal PixelExtent Extent => s_extents[size];
    }

    // --- [FRAMES]

    internal static Vector4[] Plate(PixelExtent extent, uint seed) => ProceduralFixtures.CreateHdrPlate(extent.Width, extent.Height, seed);

    internal static Seq<FrameTextures> Plates(PixelExtent extent, Seq<uint> seeds, Option<PixelExtent> output = default)
        => seeds.Map(seed => Frame(extent, Plate(extent, seed), output.IfNone(extent))).Strict();

    internal static FrameTextures Frame(PixelExtent extent, ReadOnlySpan<Vector4> pixels, PixelExtent output, FrozenDictionary<GuideRole, IMTLTexture>? guides = null)
        => new(Texture(extent, pixels), Texture(output), guides ?? []);

    internal static PixelPass Data(PixelExtent extent, Vector4[] pixels)
        => PixelPass.Of(new PixelFrame(default, extent, extent, new PixelContent.Colors(AlphaConvention.Associated), block => pixels.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block))));

    // --- [TEXTURES]

    internal static IMTLTexture Texture(PixelExtent extent, ReadOnlySpan<Vector4> pixels = default) {
        using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA32Float, (nuint)extent.Width, (nuint)extent.Height, mipmapped: false);
        (descriptor.StorageMode, descriptor.Usage) = (MTLStorageMode.Shared, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite | MTLTextureUsage.RenderTarget);
        IMTLTexture texture = Optional(Device.CreateTexture(descriptor)).ToFin(Error.New("Metal refused a frame texture.")).ThrowIfFail();
        fixed (Vector4* start = pixels)
            _ = pixels.IsEmpty ? unit : Replaced(texture, extent, (nint)start);
        return texture;
    }

    internal static Vector4[] Pixels(IMTLTexture texture) {
        Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>((int)(texture.Width * texture.Height));
        fixed (Vector4* start = pixels)
            texture.GetBytes((nint)start, texture.Width * (nuint)sizeof(Vector4), MTLRegion.Create2D(0, 0, (int)texture.Width, (int)texture.Height), 0);
        return pixels;
    }

    private static Unit Replaced(IMTLTexture texture, PixelExtent extent, nint pixels) {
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
