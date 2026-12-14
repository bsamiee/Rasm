using System.Buffers.Binary;
using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CoreImage;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Telemetry;
using TinyEXR;

namespace Rasm.Metal;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrameTextures(IMTLTexture Read, IMTLTexture Write, FrozenDictionary<GuideRole, IMTLTexture> Guides) {
    internal Option<IMTLTexture> Bound(Work work)
        => work.SwitchPartially(this,
            @default: static (_, _) => None,
            frame: static (textures, _) => Some(textures.Read),
            guide: static (textures, guide) => Optional(textures.Guides.GetValueOrDefault(guide.Role)));
}

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MetalReason : IFaultReason {
    public static readonly MetalReason Missing = new("missing");
    public static readonly MetalReason Refused = new("refused by Metal");
    public static readonly MetalReason Mismatch = new("mismatched extent");
    public static readonly MetalReason Oversize = new("over device texture limit");
    public static readonly MetalReason Failed = new("from command buffer");
    public static readonly MetalReason DenoiserFailed = new("from OIDN denoiser");
    public static readonly MetalReason OutOfMemory = new("out of memory");
    public static readonly MetalReason Overflow = new("over kernel stack depth");
    public static readonly MetalReason Timeout = new("over GPU watchdog budget");

    public string Message { get; }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PassEncoder : IDisposable {
    public const string InstrumentationName = "Rasm.Metal";

    private const int ShaperSide = 256;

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
        Context = new Lazy<Fin<CIContext>>(() => CoreImagePasses.Context(queue));
        Oidn = new OidnDevice(queue);
    }

    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue { get; }
    internal PipelineCache Pipelines { get; }
    internal TexturePool Textures { get; }
    internal MpsKernelCache MpsKernels { get; }
    internal GraphCache Graphs { get; }
    internal ScalerCache Scalers { get; }
    internal Lazy<Fin<CIContext>> Context { get; }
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
            from _ in Encoded(buffer, Some(frame), pass, progress)
            select (MPSCommandBuffer)buffer).Bracket();

    private IO<CommandStream> Opened()
        => IO.lift(() => Retained().Bind(_ => Try.lift(Started).Run().MapFail(error => {
            ReleaseStream();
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
                return new CommandStream(first, new TextureLease(Textures), ReleaseStream);
        });
    }

    private IO<IMTLTexture> Encoded(CommandStream buffer, Option<FrameTextures> frame, PixelPass pass, Option<IProgress<double>> progress)
        => (from graph in IO.lift(static () => new PassGraph(Contents))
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

    private static Option<Activity> StartSpan(string operation) {
        Activity? prior = Activity.Current;
        Option<Activity> started = Optional(s_activities.StartActivity(operation, ActivityKind.Internal, prior?.Context ?? default));
        Activity.Current = prior;
        (Seq<Activity> recorded, Seq<Activity> sampledOut) = started.ToSeq().Partition(static span => span.IsAllDataRequested);
        sampledOut.Iter(static span => span.Dispose());
        return recorded.Head;
    }

    internal static void RecordMetrics(double gpuSeconds, double scheduleSeconds, bool succeeded, string operation) {
        TagList tags = new() { { "operation", operation } };
        s_gpuFailures.Add(succeeded ? 0L : 1L, in tags);
        s_gpuDuration.Record(gpuSeconds, in tags);
        s_scheduleDuration.Record(scheduleSeconds, in tags);
    }

    // --- [CONTENT]

    private static Fin<UInt128> Contents(ImageSource source)
        => source.Switch(
            frame: static held => TexturePool.Bounded(held.Data.Extent).Map(_ => TexturePool.Digest(held.Data)),
            file: static file => TexturePool.Digest(file, new FileInfo(file.Path)));

    private IO<HashMap<UInt128, UInt128>> Identified(Seq<Node> nodes, FrameTextures frame)
        => nodes.Choose(node => frame.Bound(node.Work).Map(texture => (node.Digest, Texture: texture))).Strict() switch {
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

    public static IO<PixelFrame> Rendered(PixelPass pass, PixelExtent extent)
        => ReadBack(pass).Bind(read => IO.lift(Fault.Unless(read.Extent == extent, MetalReason.Mismatch, (read.Extent, extent)).Map(_ => read)));

    public static IO<MeasuredValue> Measure(PixelPass pass, Measurement measurement)
        => ReadBack(new PixelPass.Measured(pass, measurement)).Bind(read => IO.lift(() => Statistics.Read(measurement, read.View)));

    public static IO<ColorTransform> Bake(LutSpace space, int size, Func<PixelPass, PixelPass> chain, Gamut working, ColorEncoding target)
        => from nodes in IO.lift(Nodes(size))
           from extent in IO.lift(TexturePool.Folded(nodes))
           let linear = new ColorEncoding(working, new Transfer.Linear())
           let lattice = new PixelPass.Point(Lattice(extent, size), ColorTransform.Of([space.Back, space.Encoding.To(linear)]))
           from read in ReadBack(new PixelPass.Point(chain(lattice), linear.To(target)))
           from table in IO.lift(Lut3D.From(size, Samples(read, nodes), Vector3.Zero, Vector3.One))
           from shaper in space.Into.Steps.IsEmpty ? IO.pure(Seq<ColorTransform>()) : Shaper(space).Map(static curve => Seq(curve))
           select ColorTransform.Of(shaper.Add(new ColorTransform.Cube(table, LutInterpolation.Tetrahedral)));

    private static Fin<int> Nodes(int size)
        => size < 2 ? Fault.Of(ImagingReason.Range, size)
        : (Int128)size * size * size is var count && count <= (long)TexturePool.MaximumExtent * TexturePool.MaximumExtent ? (int)count
        : Fault.Of(MetalReason.Oversize, (size, count));

    private static IO<ColorTransform> Shaper(LutSpace space)
        => from ends in IO.lift(PixelExtent.Validated(2, 1))
           from bounds in ReadBack(new PixelPass.Point(Ramp(ends, Vector4.UnitW, Vector4.One), space.Back))
           from extent in IO.lift(PixelExtent.Validated(ShaperSide, ShaperSide))
           let low = bounds.View.Span[0, 0]
           let high = bounds.View.Span[0, 1]
           from curve in ReadBack(new PixelPass.Point(Ramp(extent, low, high), space.Into))
           from table in IO.lift(Lut1D.From(Samples(curve, ShaperSide * ShaperSide), low.AsVector3(), high.AsVector3()))
           select (ColorTransform)new ColorTransform.ChannelCurve(table);

    private static IO<PixelFrame> ReadBack(PixelPass pass)
        => from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault))))
           from encoder in For(device)
           from read in (from buffer in use(encoder.Opened())
                         from root in encoder.Encoded(buffer, None, pass, None)
                         from extent in IO.lift(PixelExtent.Validated((int)root.Width, (int)root.Height))
                         from shared in use(IO.lift(Optional(encoder.Device.CreateBuffer((nuint)extent.Width * (nuint)extent.Height * (nuint)Unsafe.SizeOf<Vector4>(), MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, extent))))
                         from frame in IO.lift(() => Committed(buffer, root, shared, extent))
                         select frame).Bracket()
           select read;

    private static unsafe Fin<PixelFrame> Committed(CommandStream buffer, IMTLTexture root, IMTLBuffer shared, PixelExtent extent) {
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
                ? Fin.Succ(new PixelFrame(default, extent, extent, block => new ReadOnlySpan<float>((void*)shared.Contents, block.Length).CopyTo(block)))
                : CommandStream.Refused(buffer);
        });
    }

    private static PixelPass.Data Ramp(PixelExtent extent, Vector4 low, Vector4 high)
        => (extent.Width * extent.Height) switch { var count => Computed(extent, count, at => Vector4.Lerp(low, high, (float)at / (count - 1))) };

    private static PixelPass.Data Lattice(PixelExtent extent, int size)
        => Computed(extent, size * size * size, node => new Vector4(node % size, node / size % size, node / (size * size), size - 1) / (size - 1));

    private static PixelPass.Data Computed(PixelExtent extent, int count, Func<int, Vector4> texel)
        => new(new ImageSource.Frame(new PixelFrame(default, extent, extent, block => {
            Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
            Vector4[] computed = [.. Enumerable.Range(0, count).Select(texel)];
            computed.CopyTo(texels);
            texels[count..].Clear();
        })));

    private static ReadOnlyMemory<float> Samples(PixelFrame frame, int count) {
        float[] samples = GC.AllocateUninitializedArray<float>(3 * count);
        frame.Block[..(4 * count)].AsSpan2D(count, 4)[.., ..3].CopyTo(samples.AsSpan().AsSpan2D(count, 3));
        return samples;
    }

    // --- [RELEASE]

    private int _active = 1;

    internal static void DisposeCached(IMTLDevice device) {
        lock (s_gate)
            s_encoders.GetValueOrDefault(device.RegistryId)?.Dispose();
    }

    private void ReleaseStream() => ignore(Interlocked.Decrement(ref _active) is 0 ? DisposeResources() : unit);

    private Unit DisposeResources() {
        using NSAutoreleasePool pool = new();
        Oidn.Dispose();
        Scalers.Dispose();
        Graphs.Dispose();
        MpsKernels.Dispose();
        Pipelines.Dispose();
        Textures.Dispose();
        Some(Context).Filter(static context => context.IsValueCreated).Bind(static context => context.Value.ToOption()).Iter(static context => context.Dispose());
        Queue.Dispose();
        return unit;
    }

    private Option<Action> Retired() {
        lock (s_gate) {
            Option<Action> release = _disposed ? None : Some(ReleaseStream);
            _disposed = true;
            _ = ReferenceEquals(s_encoders.GetValueOrDefault(Device.RegistryId), this) && s_encoders.Remove(Device.RegistryId);
            return release;
        }
    }

    public void Dispose() => Retired().Iter(static release => release());
}

internal sealed class CommandStream : MPSCommandBuffer {
    private const long WatchdogBudget = 1L << 30;

    private readonly Atom<Seq<Memo<Fin<Unit>>>> _completions = Atom(Seq<Memo<Fin<Unit>>>());
    private readonly Atom<Seq<IMTLCommandBuffer>> _committed = Atom(Seq<IMTLCommandBuffer>());
    private IMTLComputeCommandEncoder? _dispatching;
    private Action? _onDrop;
    private Action? _onCommit;
    private Action? _onRelease;
    private long _spent;
    private int _disposed;
    private volatile bool _handlerAttached;

    internal CommandStream(IMTLCommandBuffer first, TextureLease lease, Action onRelease) : base(first) {
        Lease = lease;
        _onRelease = onRelease;
    }

    internal TextureLease Lease { get; }

    internal void OnDrop(Action action) => _onDrop = action;

    internal Fin<Unit> OnCommit(IMTLTexture source, Option<FrameTextures> frame, Action<IMTLCommandBuffer> completed) {
        Option<IMTLTexture> target = frame.Map(static textures => textures.Write);
        return target.Traverse(texture =>
            Fault.Unless(source.PixelFormat is MTLPixelFormat.RGBA32Float && texture.PixelFormat == source.PixelFormat
                && texture.Supports(source.Device, MTLTextureUsage.Unknown, source.TextureType) && (texture.Handle == source.Handle || !source.SharesStorage(texture)),
                ImagingReason.Unsupported, (source.PixelFormat, texture.PixelFormat, texture.TextureType))
            .Bind(_ => Fault.Unless(texture.Width == source.Width && texture.Height == source.Height && texture.ArrayLength >= source.ArrayLength,
                MetalReason.Mismatch, ((source.Width, source.Height, source.ArrayLength), (texture.Width, texture.Height, texture.ArrayLength))))).As()
            .Map(_ => {
                _onCommit = () => {
                    target.Filter(texture => source.Handle != texture.Handle).Iter(texture => {
                        using NSAutoreleasePool pool = new();
                        using IMTLCommandBuffer root = RootCommandBuffer;
                        using IMTLBlitCommandEncoder blit = Optional(root.BlitCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, nameof(Commit))).ThrowIfFail();
                        blit.Copy(source, 0, 0, texture, 0, 0, source.ArrayLength, 1);
                        blit.EndEncoding();
                    });
                    AddCompletedHandler(completed);
                    _handlerAttached = true;
                    ignore(Lease.Began());
                };
                return unit;
            });
    }

    internal Unit ReleaseOnce() => Optional(Interlocked.Exchange(ref _onRelease, value: null)).Iter(static release => release());

    // --- [ENCODERS]

    internal Fin<IMTLComputeCommandEncoder> Dispatching(string name, long workUnits) {
        ignore(Spent(workUnits));
        return Optional(_dispatching ??= Started()).ToFin(Fault.Of(MetalReason.Refused, name));
    }

    private IMTLComputeCommandEncoder? Started() {
        using IMTLCommandBuffer root = RootCommandBuffer;
        return root.ComputeCommandEncoder;
    }

    internal CommandStream Settled() {
        Optional(Interlocked.Exchange(ref _dispatching, value: null)).Iter(static pass => {
            pass.EndEncoding();
            pass.Dispose();
        });
        return this;
    }

    // --- [SEGMENTS]

    public override void Commit() {
        ignore(Settled());
        Optional(Interlocked.Exchange(ref _onCommit, value: null)).Iter(static encode => encode());
        base.Commit();
    }

    public override void CommitAndContinue() {
        IMTLCommandBuffer segment = Settled().RootCommandBuffer;
        ignore(_committed.Swap(held => held.Add(segment)));
        _spent = 0L;
        base.CommitAndContinue();
    }

    internal Option<(double GpuStart, double ScheduleStart)> FirstTimes
        => _committed.Value.Head.Map(static segment => (segment.GpuStartTime, segment.KernelStartTime));

    internal Unit Awaiting(Func<Fin<Unit>> completion) => ignore(_completions.Swap(held => held.Add(memo(completion))));

    internal Unit Spent(long workUnits) {
        ignore(_spent > 0L && _spent + workUnits > WatchdogBudget ? fun(CommitAndContinue)() : unit);
        _spent += workUnits;
        return unit;
    }

    internal static Fin<Seq<MTLRegion>> Regions(nuint width, nuint height, long workUnits, MTLSize group) {
        long texels = WatchdogBudget / long.Max(workUnits, 1L);
        nint minimumRows = nint.Min((nint)height, group.Height);
        nint columns = nint.Min((nint)(texels / minimumRows), (nint)double.Sqrt(texels));
        nint wide = nint.Min((nint)width, nint.Max(group.Width, columns / group.Width * group.Width));
        nint tall = nint.Min((nint)height, nint.Max(group.Height, (nint)(texels / wide) / group.Height * group.Height));
        return texels < (long)nint.Min((nint)width, group.Width) * minimumRows
            ? Fault.Of(MetalReason.Timeout, (workUnits, group.Width, group.Height))
            : toSeq(Range(0, (int)(((nint)height + tall - 1) / tall))).Bind(row => toSeq(Range(0, (int)(((nint)width + wide - 1) / wide))).Map(column =>
                MTLRegion.Create2D(column * wide, row * tall, nint.Min(wide, (nint)width - (column * wide)), nint.Min(tall, (nint)height - (row * tall)))));
    }

    internal static Fin<Seq<(rasm_metal_step_window Steps, long WorkUnits)>> Windows(nuint width, nuint height, int lag, long workUnits) {
        (long wide, long tall) = ((long)width, (long)height);
        long step = long.Min(tall, (wide + lag - 1) / lag) * long.Max(workUnits, 1L);
        long span = (WatchdogBudget - (wide * tall)) / step;
        long steps = wide + (lag * (tall - 1));
        return span < 1L
            ? Fault.Of(MetalReason.Timeout, (workUnits, lag, wide, tall))
            : toSeq(Range(0, (int)((steps + span - 1) / span))).Map(window => (window * span, long.Min(steps, (window + 1) * span)) switch {
                var (start, end) => (new rasm_metal_step_window { start = (uint)start, end = (uint)end }, (step * (end - start)) + (start is 0L ? wide * tall : 0L)),
            });
    }

    internal Fin<Unit> Joined() {
        Seq<IMTLCommandBuffer> segments = _committed.Value;
        segments.Iter(static segment => segment.WaitUntilCompleted());
        Fin<Unit> drained = segments.Find(static segment => segment.Status is not MTLCommandBufferStatus.Completed).Match<Fin<Unit>>(Some: static failed => Refused(failed), None: static () => unit);
        return drained.Cons(_completions.Value.Map(static completion => completion.Value).Strict()).Traverse(static result => result).As().Map(static _ => unit);
    }

    protected override void Dispose(bool disposing) {
        using NSAutoreleasePool pool = new();
        ignore(disposing && Interlocked.Exchange(ref _disposed, 1) is 0 ? Drained() : unit);
        ignore(Lease?.Dropped(joined: disposing) is true && disposing ? Optional(Interlocked.Exchange(ref _onDrop, value: null)).Iter(static drop => drop()) : unit);
        bool handled = _handlerAttached;
        base.Dispose(disposing);
        ignore(handled ? unit : ReleaseOnce());
    }

    private Unit Drained() {
        ignore(Settled().Joined());
        _committed.Value.Iter(static segment => segment.Dispose());
        ignore(_committed.Swap(static _ => []));
        _ = Interlocked.Exchange(ref _onCommit, value: null);
        return Handle == NativeHandle.Zero ? unit : Flushed();
    }

    private Unit Flushed() {
        using IMTLCommandBuffer root = RootCommandBuffer;
        return Seq(root).Filter(static held => held.Status is MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued).Iter(static held => {
            held.Commit();
            held.WaitUntilCompleted();
        });
    }

    internal static Fault<MetalReason> Refused(IMTLCommandBuffer buffer)
        => Fault.Of(MetalReason.Failed, buffer.Status, inner: Optional(buffer.Error).Map(static error => LanguageExt.Common.Error.New(new NSErrorException(error))));
}

internal sealed class CommandScope {
    private const int Pinned = int.MaxValue;
    private const int InlineLimit = 4096;

    private readonly Option<FrameTextures> _frame;
    private readonly PassGraph _graph;
    private readonly CommandStream _stream;
    private readonly TextureLease _lease;
    private readonly string _operation;
    private readonly int _stages;
    private readonly Option<IProgress<double>> _progress;
    private Activity? _span;
    private IMTLSharedEvent? _signal;
    private int _abandoned;
    private readonly Dictionary<UInt128, MPSImage> _encoded = [];
    private Seq<MPSTemporaryImage> _held = [];
    private readonly List<MPSTemporaryImage> _temporaries = [];

    internal CommandScope(
        PassEncoder encoder, CommandStream buffer, Option<FrameTextures> frame, PassGraph graph, string operation, int stages, Option<Activity> span, Option<IProgress<double>> progress) {
        Encoder = encoder;
        _stream = buffer;
        _frame = frame;
        _graph = graph;
        _lease = buffer.Lease;
        _operation = operation;
        _stages = stages;
        _progress = progress;
        _span = span.ValueUnsafe();
        _signal = progress.Bind(_ => Optional(encoder.Device.CreateSharedEvent())).ValueUnsafe();
    }

    internal CommandStream Buffer => _stream.Settled();
    internal PassEncoder Encoder { get; }

    // --- [IMAGES]

    internal IO<MPSImage> Image(PixelPass pass)
        => IO.lift(() => _graph.Digest(pass).Bind(digest => _encoded.TryGetValue(digest, out MPSImage? image) ? Fin.Succ(image) : Fault.Of(MetalReason.Missing, ShaderCalls.Named(pass))));

    internal IO<MPSTemporaryImage> Temporary(PixelExtent extent, int readers, int channels)
        => IO.lift(TexturePool.Bounded(extent)).Map(bounded => {
            using NSAutoreleasePool pool = new();
            MPSTemporaryImage image = TexturePool.Temporary(_stream, bounded, readers, channels);
            _temporaries.Add(image);
            return image;
        });

    internal IO<IMTLBuffer> Rented(nuint length) => IO.lift(() => _lease.Buffer(length));

    internal IO<IMTLTexture> Rented(Func<MTLTextureDescriptor> shape)
        => IO.lift(() => {
            using MTLTextureDescriptor descriptor = shape();
            return _lease.Texture(descriptor);
        });

    internal Unit ReleaseTemporaries() {
        using NSAutoreleasePool pool = new();
        Seq<MPSTemporaryImage> temporaries = toSeq(_temporaries).Strict();
        _temporaries.Clear();
        return temporaries.Iter(static image => {
            ignore(image.Free());
            image.Dispose();
        });
    }

    internal IO<Unit> Dispatch(
        KernelDispatch dispatch, MPSImage destination, Seq<MPSImage> inputs, Option<IMTLBuffer> inputBuffer = default, Option<PixelExtent> codedExtent = default,
        ReadOnlyMemory<float> inlineWeights = default, Seq<MPSImage> additionalDestinations = default)
        => Encoder.Pipelines.Kernel(dispatch.Library, dispatch.Function)
            .Bind(pipeline => Dispatched(pipeline.Value, dispatch, destination, inputs, codedExtent, inputBuffer, inlineWeights, additionalDestinations)).Bracket();

    // --- [NODES]

    internal IO<MPSImage> Encoded(Seq<Node> nodes)
        => toSeq(nodes.Index()).Fold(
            IO.pure(Option<MPSImage>.None),
            (prior, entry) => prior.Bind(_ => Encoded(entry.Item, entry.Index, entry.Item.Inputs.Map(input => _encoded[input])).Map(static image => Some(image))))
            .Bind(static root => IO.lift(root.ToFin(Fault.Of(MetalReason.Missing, nameof(Node)))));

    internal Error Abandon(Error error) {
        Volatile.Write(ref _abandoned, 1);
        using (Activity? active = Interlocked.Exchange(ref _span, value: null))
            _ = active.Failed(error);
        ignore(ReleaseTemporaries());
        return error;
    }

    internal void Drop() {
        Volatile.Write(ref _abandoned, 1);
        Interlocked.Exchange(ref _span, value: null)?.Dispose();
        Interlocked.Exchange(ref _signal, value: null)?.Dispose();
    }

    internal Fin<Unit> Finished(IMTLTexture root) {
        TextureLease leased = _lease;
        Option<(double GpuStart, double ScheduleStart)> firstTimes = Buffer.FirstTimes;
        CommandStream stream = Buffer;
        string deviceName = Encoder.Device.Name;
        string op = _operation;
        int count = _stages;
        return stream.OnCommit(root, _frame, done => {
            try {
                bool succeeded = done.Status is MTLCommandBufferStatus.Completed;
                leased.Completed(succeeded);
                _ = Interlocked.Or(ref _abandoned, succeeded ? 0 : 1);
                (double gpuStart, double scheduleStart) = firstTimes.IfNone((done.GpuStartTime, done.KernelStartTime));
                double gpu = double.Max(done.GpuEndTime - gpuStart, 0d);
                double schedule = double.Max(done.KernelEndTime - scheduleStart, 0d);
                PassEncoder.RecordMetrics(gpu, schedule, succeeded, op);
                using (Activity? active = Interlocked.Exchange(ref _span, value: null)) {
                    _ = active?.SetTag("metal.device", deviceName).SetTag("metal.stages", count).SetTag("metal.gpu.duration_s", gpu).SetTag("metal.schedule.duration_s", schedule);
                    _ = !succeeded && active is not null ? active.Failed(CommandStream.Refused(done)) : unit;
                }

                Interlocked.Exchange(ref _signal, value: null)?.Dispose();
            } finally {
                stream.ReleaseOnce();
            }
        });
    }

    private IO<MPSImage> Encoded(Node node, int stage, Seq<MPSImage> inputs)
        => from counts in IO.lift(() => Pin(inputs))
           from image in Encoded(node)
           from _ in IO.lift(() => Release(counts))
           from placed in IO.lift(() => Recorded(node.Digest, image, stage))
           select placed;

    private IO<MPSImage> Encoded(Node node)
        => node.Work.Switch((Scope: this, Node: node),
            frame: static (state, frame) => state.Scope.Bound(frame, nameof(Work.Frame)),
            guide: static (state, guide) => state.Scope.Bound(guide, guide.Role),
            data: static (state, data) => state.Scope.Uploaded(state.Node.Digest, data.Source).Bind(static texture => texture.Wrap()),
            cached: static (_, cached) => cached.Texture.Wrap(),
            fusedChain: static (state, chain) =>
                from source in state.Scope.Image(chain.Source)
                from extent in Extent(source)
                from destination in state.Scope.Destination(state.Node, extent)
                from dispatched in state.Scope.Stitched(chain.Steps, source, destination)
                select destination,
            kernel: static (state, kernel) =>
                from textures in kernel.Textures.TraverseM(pass => state.Scope.Image(pass)).As()
                from extent in kernel.Extent.Match(Some: static stated => IO.pure(stated), None: () => Extent(textures[0]))
                from destination in state.Scope.Destination(state.Node, extent)
                from dispatched in kernel.Tables.TraverseM(state.Scope.Table).As().Bind(tables => state.Scope.EncodeKernel(kernel, extent, destination, textures + tables)).Bracket()
                select destination,
            filtered: static (state, filtered) => state.Scope.Transform(
                state.Node, filtered.Pass.Input, extent => Filters.Extent(filtered.Pass.Filter, extent),
                (source, destination) => Filters.Encode(state.Scope, filtered.Pass.Filter, source, destination)),
            measured: static (state, measured) => state.Scope.Transform(
                state.Node, measured.Input, extent => Statistics.Extent(measured.Measurement, extent),
                (source, destination) => Statistics.Encode(state.Scope, measured.Measurement, source, destination)),
            convolved: static (state, convolved) => state.Scope.Transform(
                state.Node, convolved.Pass.Input,
                (source, destination) => state.Scope.Image(convolved.Pass.Spread).Bind(spread => Fourier.Convolved(state.Scope, source, spread, convolved.Pass, destination))),
            speckled: static (state, speckled) => state.Scope.Generated(
                state.Node, new TensorImage(speckled.Extent, 4), destination => Fourier.Speckled(state.Scope, speckled, destination)),
            veiled: static (state, veiled) => state.Scope.Generated(
                state.Node, Fourier.Layout(veiled.Extent), destination => Fourier.Veiled(state.Scope, veiled, destination)),
            diffracted: static (state, diffracted) => state.Scope.Generated(
                state.Node, Fourier.Layout(diffracted.Extent), destination => Fourier.Diffracted(state.Scope, diffracted, destination)),
            sorted: static (state, sorted) => state.Scope.Transform(
                state.Node, sorted.Pass.Input, (source, destination) => Sorting.Sorted(state.Scope, sorted.Pass.Order, source, destination)),
            palettized: static (state, palettized) => state.Scope.Transform(
                state.Node, palettized.Input, (source, destination) => CoreImagePasses.Palettized(state.Scope, palettized.Palette, palettized.Dither, source, destination)),
            glyphs: static (state, glyphs) => state.Scope.Generated(
                state.Node, new TensorImage(glyphs.Field.Extent, 4), destination => CoreImagePasses.Glyphs(state.Scope, glyphs.Field, destination)),
            denoised: static (state, denoised) => state.Scope.Transform(
                state.Node, denoised.Pass.Input, (source, destination) => Denoiser.Denoised(state.Scope, denoised.Pass, source, destination)),
            upscaled: static (state, upscaled) => state.Scope.Transform(
                state.Node, upscaled.Pass.Input, _ => upscaled.Pass.Extent, (source, destination) => Upscaling.Encode(state.Scope, upscaled.Pass, source, destination)));

    private IO<MPSImage> Generated(Node node, TensorImage shape, Func<MPSImage, IO<Unit>> encode)
        => Destination(node, shape).Bind(destination => encode(destination).Map(_ => destination));

    private IO<MPSImage> Transform(Node node, PixelPass input, Func<MPSImage, MPSImage, IO<Unit>> encode) => Transform(node, input, identity, encode);

    private IO<MPSImage> Transform(Node node, PixelPass input, Func<PixelExtent, PixelExtent> sized, Func<MPSImage, MPSImage, IO<Unit>> encode)
        => from source in Image(input)
           from extent in Extent(source)
           from destination in Destination(node, sized(extent))
           from _ in encode(source, destination)
           select destination;

    private MPSImage Recorded(UInt128 digest, MPSImage image, int stage) {
        _encoded[digest] = image;
        Signal(stage);
        return image;
    }

    private void Signal(int stage)
        => Optional(_signal).Iter(shared => {
            ulong value = (ulong)(stage + 1);
            double fraction = (double)value / _stages;
            shared.NotifyListener(MTLSharedEventListener.SharedListener, value, (_, _) =>
                _progress.Filter(_ => Volatile.Read(ref _abandoned) is 0).Iter(reporter => reporter.Report(fraction)));
            Buffer.EncodeSignal(shared, value);
        });

    // --- [READ_COUNTS]

    private Seq<(MPSTemporaryImage Image, nuint Count)> Pin(Seq<MPSImage> inputs) {
        Seq<(MPSTemporaryImage Image, nuint Count)> counts = toSeq(inputs.OfType<MPSTemporaryImage>()).Distinct().Map(static image => (Image: image, Count: image.ReadCount)).Strict();
        counts.Iter(static entry => entry.Image.ReadCount = Pinned);
        _held = counts.Map(static entry => entry.Image).Strict();
        return counts;
    }

    private Unit Release(Seq<(MPSTemporaryImage Image, nuint Count)> counts) {
        _held = [];
        return counts.Iter(static entry => entry.Image.ReadCount = entry.Count - 1);
    }

    private Unit Read(MPSImage image)
        => image is MPSTemporaryImage temporary && !_held.Exists(pinned => ReferenceEquals(pinned, temporary)) && temporary.ReadCount is > 0 and var reads
            ? ignore(temporary.ReadCount = reads - 1)
            : unit;

    // --- [DESTINATIONS]

    private IO<MPSImage> Destination(Node node, PixelExtent extent) => Destination(node, new TensorImage(extent, 4));

    private IO<MPSImage> Destination(Node node, TensorImage shape)
        => node.Key.IsNone && node.Readers > 0
            ? Temporary(shape.Extent, node.Readers, shape.Channels).Map(static image => (MPSImage)image)
            : IO.lift(() => node.Key.IsSome ? Encoder.Textures.Persistent(shape.Extent, shape.Channels).Map(texture => _lease.Made(node.Key, texture)) : _lease.Texture(shape.Extent, shape.Channels))
                .Bind(static texture => texture.Wrap());

    private IO<MPSImage> Bound(Work work, object subject)
        => IO.lift(_frame.Bind(textures => textures.Bound(work)).ToFin(Fault.Of(MetalReason.Missing, subject))).Bind(static found => found.Wrap());

    private static IO<PixelExtent> Extent(MPSImage image) => IO.lift(PixelExtent.Validated((int)image.Width, (int)image.Height));

    // --- [TEXTURES]

    private IO<IMTLTexture> Content(TextureKey key, IO<IMTLTexture> made)
        => IO.lift(() => _lease.Found(key)).Bind(found => found.Match(Some: static texture => IO.pure(texture), None: () => made.Map(texture => _lease.Made(key, texture))));

    private IO<IMTLTexture> Uploaded(UInt128 digest, ImageSource source)
        => Content(TextureKey.Pass(digest), source.Switch(Encoder.Textures,
            frame: static (textures, held) => IO.lift(() => textures.Uploaded(held.Data)),
            file: static (textures, file) => ImageDecoding.Read(file.Path, file.Layer).Bind(decoded => IO.lift(textures.Uploaded(decoded)))));

    internal IO<MPSImage> Table(PixelTable table)
        => Content(new TextureKey(typeof(PixelTable), TexturePool.Digest(table)), IO.lift(() => Encoder.Textures.Uploaded(table))).Bind(static texture => texture.Wrap());

    private IO<Seq<(int Offset, MPSImage Image)>> Handles(Seq<Binding> bindings) => bindings.TraverseM(binding => Handle(binding.Source).Map(image => (binding.Offset, image))).As();

    private IO<MPSImage> Handle(TextureBinding source)
        => source.Switch(this,
            pass: static (scope, held) => scope.Image(held.Source),
            texels: static (scope, texels) => scope.Content(new TextureKey(typeof(TextureBinding.Texels), TexturePool.Digest(texels)), IO.lift(() => scope.Encoder.Textures.Uploaded(texels))).Bind(static texture => texture.Wrap()),
            lattice: static (scope, lattice) => scope.Content(new TextureKey(typeof(TextureBinding.Lattice), TexturePool.Digest(lattice)), IO.lift(() => scope.Encoder.Textures.Uploaded(lattice))).Bind(static texture => texture.Wrap()),
            curve: static (scope, curve) => scope.Content(new TextureKey(typeof(TextureBinding.Curve), TexturePool.Digest(curve)), IO.lift(() => scope.Encoder.Textures.Uploaded(curve))).Bind(static texture => texture.Wrap()));

    // --- [ENCODING]

    private IO<Unit> Stitched(Seq<KernelDispatch> steps, MPSImage source, MPSImage destination)
        => steps.Map(static step => step.Function) switch {
            var functions => Encoder.Pipelines.Run(functions).Bind(pipeline => Dispatched(
                pipeline.Value, Parameters.NoArguments.Record(steps.Map(static step => step.Parameters)).Called(string.Join(' ', functions)),
                destination, [source])).Bracket(),
        };

    private IO<Unit> EncodeKernel(Work.Kernel kernel, PixelExtent extent, MPSImage destination, Seq<MPSImage> inputs)
        => kernel.Coded.Match(
            None: () => Dispatch(kernel.Dispatch, destination, inputs),
            Some: coded => coded.Resampling.Match(
                None: () => Dispatch(kernel.Dispatch, destination, inputs, codedExtent: Some(coded.Extent)),
                Some: steps => (coded.Extent == extent, inputs[0].Texture.PixelFormat == destination.Texture.PixelFormat, steps.Into.IsEmpty) switch {
                    (true, true, _) => this.Copy(inputs[0], destination, extent),
                    (true, false, _) => Dispatch(kernel.Dispatch with { WorkUnits = 1L }, destination, inputs),
                    (false, _, true) => Dispatch(kernel.Dispatch, destination, inputs, codedExtent: Some(coded.Extent)),
                    (false, _, false) =>
                        from signal in Temporary(extent, 1, 4)
                        from encoded in Stitched(steps.Into, inputs[0], signal)
                        from resized in Temporary(extent, 1, 4)
                        from sampled in Dispatch(kernel.Dispatch, resized, [signal], codedExtent: Some(coded.Extent))
                        from decoded in Stitched(steps.Back, resized, destination)
                        select decoded,
                }));

    private IO<Unit> Dispatched(
        IMTLComputePipelineState pipeline, KernelDispatch dispatch, MPSImage destination, Seq<MPSImage> inputs, Option<PixelExtent> codedExtent = default,
        Option<IMTLBuffer> inputBuffer = default, ReadOnlyMemory<float> inlineWeights = default, Seq<MPSImage> additionalDestinations = default)
        => (from pieces in IO.lift(Pieces(pipeline, dispatch, destination, codedExtent))
            from handles in Handles(dispatch.Parameters.Bindings)
            from arguments in Argument<byte>(Arguments(dispatch.Parameters, handles), 0)
            from weights in inlineWeights.IsEmpty ? IO.pure<Action<IMTLComputeCommandEncoder>>(pass => inputBuffer.Iter(input => pass.SetBuffer(input, 0, 2))) : Argument(inlineWeights, 2)
            from issued in IO.lift(() => Issued(dispatch.Function, pipeline, pieces, destination.Cons(additionalDestinations) + inputs, handles.Map(static handle => handle.Image), arguments + weights))
            from _ in IO.lift(() => (inputs + handles.Map(static handle => handle.Image)).Distinct().Iter(image => Read(image)))
            select unit).Bracket();

    private static Fin<Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long WorkUnits)>> Pieces(
        IMTLComputePipelineState pipeline, KernelDispatch dispatch, MPSImage destination, Option<PixelExtent> codedExtent)
        => (dispatch.Vertical
            ? new MTLSize((nint)(pipeline.MaxTotalThreadsPerThreadgroup / pipeline.ThreadExecutionWidth), (nint)pipeline.ThreadExecutionWidth, 1)
            : new MTLSize((nint)pipeline.ThreadExecutionWidth, (nint)(pipeline.MaxTotalThreadsPerThreadgroup / pipeline.ThreadExecutionWidth), 1)) switch {
                var threads => dispatch.Wavefront.Match(
                    Some: lag => CommandStream.Windows(destination.Width, destination.Height, lag, dispatch.WorkUnits).Map(windows => windows.Map(window => (
                        Bound: Parameters.Of(window.Steps).Bytes, Grid: new MTLSize(nint.Min(threads.Width, (nint)destination.Width), nint.Min(threads.Height, (nint)destination.Height), 1), Group: threads,
                        window.WorkUnits))),
                    None: () =>
                        from work in codedExtent.Match(
                            Some: coded => TexturePool.Bounded(coded).Map(extent => CodecWork(extent, destination.Width, destination.Height, dispatch.WorkUnits, threads)),
                            None: () => dispatch.WorkUnits)
                        let width = codedExtent.IsSome ? PaddedLength(destination.Width, threads.Width) : destination.Width
                        let height = codedExtent.IsSome ? PaddedLength(destination.Height, threads.Height) : destination.Height
                        from regions in CommandStream.Regions(width, height, work, threads)
                        select regions.Map(region => (
                            Bound: Parameters.Of(new rasm_metal_grid_origin { x = (uint)region.Origin.X, y = (uint)region.Origin.Y }).Bytes,
                            Grid: new MTLSize(
                                nint.Min(region.Size.Width, (nint)destination.Width - region.Origin.X), nint.Min(region.Size.Height, (nint)destination.Height - region.Origin.Y), 1),
                            Group: threads,
                            WorkUnits: region.Size.Width * region.Size.Height * work))),
            };

    private static nuint PaddedLength(nuint extent, nint lanes)
        => extent <= (nuint)lanes ? extent : (extent + (nuint)lanes - 1) / (nuint)lanes * (nuint)lanes;

    private static long CodecWork(PixelExtent coded, nuint width, nuint height, long work, MTLSize group) {
        long columns = long.Min((long)width, group.Width);
        long rows = long.Min((long)height, group.Height);
        (long Padded, long Box, long Tent) horizontal = CodecSpan((long)width, coded.Width, columns, 32);
        (long Padded, long Box, long Tent) vertical = CodecSpan((long)height, coded.Height, rows, 16);
        long lanes = columns * rows;
        Int128 codedSamples = horizontal.Padded * vertical.Padded;
        long frameSamples = horizontal.Box * vertical.Box;
        long tentVisits = horizontal.Tent * vertical.Tent;
        Int128 groupWork = (codedSamples * work) + frameSamples;
        Int128 workPerLane = (groupWork + lanes - 1) / lanes;
        return long.CreateSaturating(workPerLane + tentVisits);
    }

    private static (long Padded, long Box, long Tent) CodecSpan(long frame, long coded, long lanes, long mcu) {
        long reach = (coded + frame - 1) / frame;
        long tentTaps = (2 * reach) + 1;
        long codedIntervals = (((lanes - 1) * coded) + frame - 1) / frame;
        long taps = long.Min(coded, codedIntervals + tentTaps);
        long padded = Blocks(mcu) * mcu;
        long boxTaps = long.Max(1, frame / coded) + 1;
        return (padded, padded * boxTaps, Blocks(8) * tentTaps);

        long Blocks(long block) => long.Min((coded + block - 1) / block, (taps + (2 * block) - 2) / block);
    }

    private static ReadOnlyMemory<byte> Arguments(Parameters parameters, Seq<(int Offset, MPSImage Image)> handles) {
        byte[] bytes = new byte[(int.Max(parameters.Bytes.Length, Parameters.s_span) + Parameters.s_span - 1) / Parameters.s_span * Parameters.s_span];
        parameters.Bytes.CopyTo(bytes);
        handles.Iter(handle => BinaryPrimitives.WriteUInt64LittleEndian(bytes.AsSpan(handle.Offset), handle.Image.Texture.GpuResourceId.Impl));
        return bytes;
    }

    private IO<Action<IMTLComputeCommandEncoder>> Argument<T>(ReadOnlyMemory<T> values, nuint slot) where T : unmanaged
        => (long)values.Length * Unsafe.SizeOf<T>() <= InlineLimit
            ? IO.pure<Action<IMTLComputeCommandEncoder>>(pass => Inlined(pass, values.Span, slot))
            : use(IO.lift(() => Shared(values.Span))).Map<Action<IMTLComputeCommandEncoder>>(buffer => pass => pass.SetBuffer(buffer, 0, slot));

    private Fin<IMTLBuffer> Shared<T>(ReadOnlySpan<T> values) where T : unmanaged {
        nuint length = (nuint)values.Length * (nuint)Unsafe.SizeOf<T>();
        fixed (T* start = values)
            return Optional(Encoder.Device.CreateBuffer((nint)start, length, MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, length));
    }

    private static void Inlined<T>(IMTLComputeCommandEncoder pass, ReadOnlySpan<T> values, nuint slot) where T : unmanaged {
        fixed (T* start = values)
            pass.SetBytes((nint)start, (nuint)values.Length * (nuint)Unsafe.SizeOf<T>(), slot);
    }

    private Fin<Unit> Issued(
        string name, IMTLComputePipelineState pipeline, Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long WorkUnits)> pieces,
        Seq<MPSImage> images, Seq<MPSImage> handles, Action<IMTLComputeCommandEncoder> bindBuffers) {
        using NSAutoreleasePool pool = new();
        Seq<(IMTLTexture Texture, nuint Index)> slots = images.Map(static (image, index) => (image.Texture, (nuint)index)).Strict();
        Seq<IMTLTexture> resident = handles.Map(static image => image.Texture).Strict();
        return pieces.Fold(Fin.Succ(Option<IMTLComputeCommandEncoder>.None), (encoded, piece) => encoded.Bind(prior => _stream.Dispatching(name, piece.WorkUnits).Map(pass => {
            ignore(prior.Exists(bound => ReferenceEquals(bound, pass)) ? unit : Bound(pass));
            Inlined(pass, piece.Bound.AsSpan(), 1);
            pass.DispatchThreads(piece.Grid, piece.Group);
            return Some(pass);
        }))).Map(static _ => unit);

        Unit Bound(IMTLComputeCommandEncoder pass) {
            pass.InsertDebugSignpost(name);
            pass.SetComputePipelineState(pipeline);
            bindBuffers(pass);
            slots.Iter(slot => pass.SetTexture(slot.Texture, slot.Index));
            return resident.Iter(texture => pass.UseResource(texture, MTLResourceUsage.Read));
        }
    }
}
