using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using CoreImage;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using TinyEXR;

namespace Rasm.Metal;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrameTextures(IMTLTexture Read, IMTLTexture Write, FrozenDictionary<GuideRole, IMTLTexture> Guides) {
    internal Option<IMTLTexture> Bound(Work.Supplied work)
        => work switch {
            Work.Frame => Some(Read),
            Work.Guide guide => Optional(Guides.GetValueOrDefault(guide.Role)),
        };
}

public sealed record FramePixels(PixelExtent Extent) {
    public Option<PixelFrame> Frame { get; init; }
    public HashMap<GuideRole, PixelFrame> Guides { get; init; }

    public static implicit operator FramePixels(PixelExtent extent) => new(extent);

    public static implicit operator FramePixels(PixelFrame frame) => new(frame.Extent) { Frame = frame };
}

// --- [TYPES] ---------------------------------------------------------------------------

internal interface ITexels {
    public Vector4 At(int index);
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PassEncoder : IDisposable {
    public const string InstrumentationName = "Rasm.Metal";

    private const int ShaperSide = 256;
    private const int TexelsPerThread = 1 << 16;

    private static readonly string? s_instrumentationVersion = typeof(PassEncoder).Assembly.GetName().Version?.ToString();
    private static readonly ActivitySource s_activities = new(InstrumentationName, s_instrumentationVersion);
    private static readonly Meter s_metrics = new(InstrumentationName, s_instrumentationVersion);
    private static readonly Histogram<double> s_gpuDuration = s_metrics.CreateHistogram<double>("rasm.metal.gpu.duration", "s");
    private static readonly Histogram<double> s_scheduleDuration = s_metrics.CreateHistogram<double>("rasm.metal.schedule.duration", "s");
    private static readonly Counter<long> s_gpuFailures = s_metrics.CreateCounter<long>("rasm.metal.gpu.failures");

    private static readonly Dictionary<ulong, PassEncoder> s_encoders = [];
    private static readonly Lock s_gate = new();

    private bool _disposed;

    private PassEncoder(IMTLDevice device, IMTLCommandQueue queue) {
        Device = device;
        Queue = queue;
        Pipelines = new PipelineCache(device);
        Textures = new TexturePool(device);
        MpsKernels = new MpsKernelCache(device);
        Graphs = new GraphCache(device);
        Scalers = new ScalerCache(device);
        Context = new HeldResource<CIContext>(() => CoreImagePasses.Context(queue));
        Oidn = new OidnDevice(queue);
    }

    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue { get; }
    internal PipelineCache Pipelines { get; }
    internal TexturePool Textures { get; }
    internal MpsKernelCache MpsKernels { get; }
    internal GraphCache Graphs { get; }
    internal ScalerCache Scalers { get; }
    internal HeldResource<CIContext> Context { get; }
    internal OidnDevice Oidn { get; }

    // --- [FRAMES]

    public static IO<PassEncoder> For(IMTLDevice device)
        => IO.lift(() => {
            lock (s_gate) {
                ulong id = device.RegistryId;
                return s_encoders.TryGetValue(id, out PassEncoder? held)
                    ? held
                    : Optional(device.CreateCommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)).Map(queue => s_encoders[id] = new PassEncoder(device, queue));
            }
        });

    public IO<MPSCommandBuffer> Encode(PixelPass pass, FrameTextures frame, Option<IProgress<double>> progress = default)
        => (from buffer in Opened()
            from _ in Encoded(buffer, Some(frame), pass, progress, None)
            select (MPSCommandBuffer)buffer).Bracket();

    private IO<CommandStream> Opened()
        => IO.lift(() => Retained().Bind(_ => Try.lift(Started).Run().MapFail(error => {
            ignore(ReleaseStream());
            return error;
        })));

    private Fin<Unit> Retained() {
        lock (s_gate)
            return _disposed ? Error.New(new ObjectDisposedException(nameof(PassEncoder))) : ignore(Interlocked.Increment(ref _active));
    }

    private Fin<CommandStream> Started() {
        using NSAutoreleasePool pool = new();
        return Optional(Queue.CommandBuffer()).ToFin(Fault.Of(MetalReason.Refused, Device.Name)).Map(first => {
            using (first)
                return new CommandStream(first, new TextureLease(Textures), () => ignore(ReleaseStream()));
        });
    }

    private IO<IMTLTexture> Encoded(CommandStream buffer, Option<FrameTextures> frame, PixelPass pass, Option<IProgress<double>> progress, Option<FramePixels> supplied)
        => (from graph in IO.lift(() => new PassGraph(Contents, supplied))
            from contents in frame.Match(Some: textures => IO.lift(() => graph.Identified(pass)).Bind(nodes => Identified(nodes, textures)), None: static () => IO.pure(HashMap<UInt128, UInt128>()))
            from nodes in IO.lift(graph.Compiled(pass, contents, buffer.Lease.Found))
            let operation = JsonNamingPolicy.SnakeCaseLower.ConvertName(frame.IsSome ? nameof(Work.Frame) : nameof(ReadBack))
            from scope in IO.lift(() => {
                buffer.Label = operation;
                CommandScope opened = new(this, buffer, frame, graph, operation, nodes.Count, StartSpan(operation), progress);
                buffer.OnDrop(opened.Drop);
                return opened;
            })
            from root in scope.Encoded(nodes).Map(static root => root.Texture).Bracket().MapFail(scope.Abandon)
            from released in IO.lift(scope.ReleaseTemporaries)
            from joined in IO.lift(buffer.Joined().MapFail(scope.Abandon))
            from _ in IO.lift(scope.Finished(root).MapFail(scope.Abandon))
            select root).MapFail(error => {
                buffer.Dispose();
                return error;
            });

    private static Activity? StartSpan(string operation) {
        Activity? prior = Activity.Current;
        Activity? started = s_activities.StartActivity(operation, ActivityKind.Internal, prior?.Context ?? default);
        Activity.Current = prior;
        return started;
    }

    internal static void RecordMetrics(double gpuSeconds, double scheduleSeconds, bool succeeded, string operation) {
        TagList tags = new() { { "operation", operation } };
        s_gpuFailures.Add(succeeded ? 0L : 1L, in tags);
        s_gpuDuration.Record(gpuSeconds, in tags);
        s_scheduleDuration.Record(scheduleSeconds, in tags);
    }

    // --- [CONTENT]

    private static Fin<UInt128> Contents(ImageSource source)
        => source switch {
            ImageSource.Frame held => TexturePool.Bounded(held.Data.Extent).Map(_ => TexturePool.Digest(held.Data)),
            ImageSource.File file => TexturePool.Digest(file, new FileInfo(file.Path)),
        };

    private IO<HashMap<UInt128, UInt128>> Identified(Seq<Node> nodes, FrameTextures frame)
        => nodes.Choose(node => Optional(node.Work as Work.Supplied).Bind(frame.Bound).Map(texture => (node.Digest, Texture: texture))).Strict() switch {
            [] => IO.pure(HashMap<UInt128, UInt128>()),
            var bound => (from pipeline in Pipelines.Kernel(typeof(PassEncoder).Assembly, "texture_digest")
                          from sums in use(IO.lift(() => Optional(Device.CreateBuffer((nuint)(bound.Count * Unsafe.SizeOf<UInt128>()), MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, bound.Count))))
                          from valid in bound.Find(entry => !entry.Texture.Supports(Device, MTLTextureUsage.ShaderRead)).Match(
                              Some: static entry => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, (entry.Texture.Label, entry.Texture.TextureType, entry.Texture.StorageMode, entry.Texture.Usage))),
                              None: static () => IO.pure(unit))
                          from digests in Digested(pipeline.Value, bound, sums)
                          select digests).Bracket(),
        };

    private unsafe IO<HashMap<UInt128, UInt128>> Digested(IMTLComputePipelineState pipeline, Seq<(UInt128 Digest, IMTLTexture Texture)> bound, IMTLBuffer sums)
        => IO.lift(() => {
            using NSAutoreleasePool pool = new();
            using IMTLCommandBuffer? buffer = Queue.CommandBuffer();
            using IMTLComputeCommandEncoder? pass = buffer?.ComputeCommandEncoderDispatch(MTLDispatchType.Concurrent);
            return buffer is null || pass is null ? Fault.Of(MetalReason.Refused, Device.Name) : Dispatch(buffer, pass);

            Fin<HashMap<UInt128, UInt128>> Dispatch(IMTLCommandBuffer commands, IMTLComputeCommandEncoder encoder) {
                UInt128* data = (UInt128*)sums.Contents;
                new Span<UInt128>(data, bound.Count).Clear();
                encoder.SetComputePipelineState(pipeline);
                MTLSize group = new((nint)pipeline.ThreadExecutionWidth, (nint)(pipeline.MaxTotalThreadsPerThreadgroup / pipeline.ThreadExecutionWidth), 1);
                bound.AsIterable().Iter((entry, at) => {
                    encoder.SetTexture(entry.Texture, 0);
                    encoder.SetBuffer(sums, (nuint)(at * sizeof(UInt128)), 0);
                    encoder.DispatchThreads(new MTLSize((nint)entry.Texture.Width, (nint)entry.Texture.Height, 1), group);
                });
                encoder.EndEncoding();
                commands.Commit();
                commands.WaitUntilCompleted();
                return commands.Status is MTLCommandBufferStatus.Completed
                    ? toHashMap(bound.Map((entry, index) => (entry.Digest, data[index])))
                    : CommandStream.Refused(commands);
            }
        });

    // --- [READ_BACKS]

    public static IO<PixelFrame> Rendered(PixelPass pass, FramePixels frame)
        => ReadBack(pass, frame).Bind(read => IO.lift(Fault.Unless(read.Extent == frame.Extent, MetalReason.Mismatch, (read.Extent, frame.Extent)).Map(_ => read)));

    public static IO<MeasuredValue> Measure(PixelPass pass, Measurement measurement)
        => ReadBack(new PixelPass.Measured(pass, measurement), None).Bind(read => IO.lift(() => Statistics.Read(measurement, read.View)));

    public static IO<ColorTransform> Bake(LutSpace space, int size, Func<PixelPass, PixelPass> chain, Gamut working, ColorEncoding target)
        => from nodes in IO.lift(Nodes(size))
           from extent in IO.lift(TexturePool.Folded(nodes))
           let linear = new ColorEncoding(working, new Transfer.Linear())
           let lattice = new PixelPass.Point(Lattice(extent, size), ColorTransform.Of([space.Back, space.Encoding.To(linear)]))
           from read in ReadBack(new PixelPass.Point(chain(lattice), linear.To(target)), None)
           from table in IO.lift(Lut3D.From(size, Samples(read, nodes), Vector3.Zero, Vector3.One))
           from shaper in space.Into.Steps.IsEmpty ? IO.pure(Seq<ColorTransform>()) : Shaper(space).Map(static curve => Seq(curve))
           select ColorTransform.Of(shaper.Add(new ColorTransform.Cube(table, LutInterpolation.Tetrahedral)));

    private static Fin<int> Nodes(int size)
        => size < 2 ? Fault.Of(ImagingReason.Range, size)
        : (Int128)size * size * size is var count && count <= (long)TexturePool.MaximumExtent * TexturePool.MaximumExtent ? (int)count
        : Fault.Of(MetalReason.Oversize, (size, count));

    private static IO<ColorTransform> Shaper(LutSpace space)
        => from ends in IO.lift(PixelExtent.Validated(2, 1))
           from bounds in ReadBack(new PixelPass.Point(Ramp(ends, Vector4.UnitW, Vector4.One), space.Back), None)
           from extent in IO.lift(PixelExtent.Validated(ShaperSide, ShaperSide))
           let low = bounds.View.Span[0, 0]
           let high = bounds.View.Span[0, 1]
           from curve in ReadBack(new PixelPass.Point(Ramp(extent, low, high), space.Into), None)
           from table in IO.lift(Lut1D.From(Samples(curve, ShaperSide * ShaperSide), low.AsVector3(), high.AsVector3()))
           select (ColorTransform)new ColorTransform.ChannelCurve(table);

    private static IO<PixelFrame> ReadBack(PixelPass pass, Option<FramePixels> supplied)
        => from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault))))
           from encoder in For(device)
           from read in (from buffer in use(encoder.Opened())
                         from root in encoder.Encoded(buffer, None, pass, None, supplied)
                         from extent in IO.lift(PixelExtent.Validated((int)root.Width, (int)root.Height))
                         from shared in use(IO.lift(Optional(encoder.Device.CreateBuffer((nuint)extent.Width * (nuint)extent.Height * (nuint)Unsafe.SizeOf<Vector4>(), MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, extent))))
                         from frame in IO.lift(() => Committed(buffer, root, shared, extent, pass.Content))
                         select frame).Bracket()
           select read;

    private static unsafe Fin<PixelFrame> Committed(CommandStream buffer, IMTLTexture root, IMTLBuffer shared, PixelExtent extent, PixelContent content) {
        using NSAutoreleasePool pool = new();
        using IMTLCommandBuffer commands = buffer.RootCommandBuffer;
        return Optional(commands.BlitCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, nameof(Committed))).Bind(blit => {
            using (blit) {
                nuint row = (nuint)(extent.Width * sizeof(Vector4));
                blit.CopyFromTexture(root, 0, 0, new MTLOrigin(0, 0, 0), new MTLSize(extent.Width, extent.Height, 1), shared, 0, row, row * (nuint)extent.Height);
                blit.EndEncoding();
            }

            buffer.Commit();
            buffer.WaitUntilCompleted();
            return buffer.Status is MTLCommandBufferStatus.Completed
                ? Fin.Succ(new PixelFrame(default, extent, extent, content, block => new ReadOnlySpan<float>((void*)shared.Contents, block.Length).CopyTo(block)))
                : CommandStream.Refused(buffer);
        });
    }

    private static PixelPass Ramp(PixelExtent extent, Vector4 low, Vector4 high) => Computed(extent, extent.Width * extent.Height, new Interpolated(low, high, extent.Width * extent.Height - 1));

    private static PixelPass Lattice(PixelExtent extent, int size) => Computed(extent, size * size * size, new Noded(size));

    private static unsafe PixelPass Computed<TTexels>(PixelExtent extent, int count, TTexels texels) where TTexels : struct, ITexels
        => PixelPass.Of(new PixelFrame(default, extent, extent, new PixelContent.Values(), block => {
            block[(4 * count)..].Clear();
            fixed (float* start = block)
                ParallelHelper.For(0, count, new Placed<TTexels>((Vector4*)start, texels), TexelsPerThread);
        }));

    private readonly struct Interpolated(Vector4 low, Vector4 high, int last) : ITexels {
        public Vector4 At(int index) => Vector4.Lerp(low, high, (float)index / last);
    }

    private readonly struct Noded(int size) : ITexels {
        public Vector4 At(int index) {
            (int blue, int plane) = int.DivRem(index, size * size);
            (int green, int red) = int.DivRem(plane, size);
            return new Vector4(red, green, blue, size - 1) / (size - 1);
        }
    }

    private readonly unsafe struct Placed<TTexels>(Vector4* destination, TTexels texels) : IAction where TTexels : struct, ITexels {
        public void Invoke(int i) => destination[i] = texels.At(i);
    }

    private static ReadOnlyMemory<float> Samples(PixelFrame frame, int count) {
        float[] samples = GC.AllocateUninitializedArray<float>(3 * count);
        frame.Block[..(4 * count)].AsSpan2D(count, 4)[.., ..3].CopyTo(samples.AsSpan().AsSpan2D(count, 3));
        return samples;
    }

    // --- [RELEASE]

    private int _active = 1;

    internal static void DisposeCached(IMTLDevice device) => Cached(device.RegistryId).Iter(static encoder => encoder.Dispose());

    private static Option<PassEncoder> Cached(ulong id) {
        lock (s_gate)
            return Optional(s_encoders.GetValueOrDefault(id));
    }

    private Unit ReleaseStream() => Interlocked.Decrement(ref _active) is 0 ? DisposeResources() : unit;

    private Unit DisposeResources() {
        using NSAutoreleasePool pool = new();
        Oidn.Dispose();
        Scalers.Dispose();
        Graphs.Dispose();
        MpsKernels.Dispose();
        Pipelines.Dispose();
        Textures.Dispose();
        Context.Dispose();
        Queue.Dispose();
        return unit;
    }

    private Option<PassEncoder> Retired() {
        lock (s_gate) {
            Option<PassEncoder> open = _disposed ? None : Some(this);
            _disposed = true;
            ICollection<KeyValuePair<ulong, PassEncoder>> held = s_encoders;
            held.Remove(new(Device.RegistryId, this));
            return open;
        }
    }

    public void Dispose() => Retired().Iter(static encoder => encoder.ReleaseStream());
}
