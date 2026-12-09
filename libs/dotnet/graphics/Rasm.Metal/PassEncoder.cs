using System.Buffers.Binary;
using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CoreImage;
using Foundation;
using Metal;
using MetalPerformanceShaders;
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
    internal Option<IMTLTexture> Bound(Work work) =>
        work is Work.Frame ? Some(Read) : work is Work.Guide guide && Guides.TryGetValue(guide.Role, out IMTLTexture? texture) ? Some(texture) : None;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
internal abstract partial record Output {
    internal sealed record Frame(MPSImage Target) : Output;
    internal sealed record ReadBack : Output;
}

// --- [ERRORS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MetalReason : IFaultReason {
    public static readonly MetalReason Missing = new("missing");
    public static readonly MetalReason Refused = new("refused by Metal");
    public static readonly MetalReason Mismatch = new("mismatched extent");
    public static readonly MetalReason Oversize = new("over device texture limit");
    public static readonly MetalReason Failed = new("from command buffer");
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
    private static readonly Histogram<double> s_kernelDuration = s_metrics.CreateHistogram<double>("rasm.metal.kernel.duration", "s");
    private static readonly Counter<long> s_gpuFailures = s_metrics.CreateCounter<long>("rasm.metal.gpu.failures");

    private static readonly Dictionary<ulong, PassEncoder> s_encoders = [];
    private static readonly Lock s_gate = new();

    static PassEncoder() => MTLDevice.GetAllDevices(static (device, _) => Evict(device), out _);

    private PassEncoder(IMTLDevice device, IMTLCommandQueue queue) {
        Device = device;
        Queue = queue;
        Pipelines = new PipelineCache(device);
        Textures = new TexturePool(device);
        MpsKernels = new MpsKernelCache(device);
        Graphs = new GraphCache(device);
        Scalers = new ScalerCache(device);
        Context = new Lazy<Fin<CIContext>>(() => CoreImagePasses.Context(device));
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

    public static IO<PassEncoder> For(IMTLDevice device) =>
        IO.lift(() => {
            lock (s_gate) {
                Fin<PassEncoder> encoder = s_encoders.TryGetValue(device.RegistryId, out PassEncoder? held)
                    ? held
                    : Optional(device.CreateCommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)).Map(queue => new PassEncoder(device, queue));
                encoder.IfSucc(opened => s_encoders[device.RegistryId] = opened);
                return encoder;
            }
        });

    public IO<MPSCommandBuffer> Encode(PixelPass pass, FrameTextures frame, Option<IProgress<double>> progress = default) =>
        (from target in frame.Write.Wrap()
         from buffer in Opened()
         from _ in Encoded(buffer, Some(frame), pass, new Output.Frame(target), progress)
         select (MPSCommandBuffer)buffer).Bracket();

    private IO<CommandStream> Opened() =>
        IO.lift(() => Optional(Queue.CommandBuffer()).ToFin(Fault.Of(MetalReason.Refused, Device.Name)).Map(first => new CommandStream(first, new TextureLease(Textures))));

    private IO<IMTLTexture> Encoded(CommandStream buffer, Option<FrameTextures> frame, PixelPass pass, Output output, Option<IProgress<double>> progress) =>
        (from graph in IO.lift(static () => new PassGraph(Contents))
         from contents in frame.Match(Some: textures => Identified(graph.Identified(pass), textures), None: static () => IO.pure(HashMap<UInt128, UInt128>()))
         from nodes in IO.lift(() => graph.Compiled(pass, contents, buffer.Lease.Found))
         let operation = ShaderCalls.Named(output)
         from scope in IO.lift(() => {
             buffer.Label = operation;
             CommandScope opened = new(this, buffer, frame, graph, operation, nodes.Count, StartSpan(operation), progress);
             buffer.OnDrop(opened.Drop);
             return opened;
         })
         from root in scope.Encoded(nodes, output).Map(static root => root.Texture).Bracket().MapFail(scope.Abandon)
         from joined in IO.lift(buffer.Joined().MapFail(scope.Abandon))
         from _ in IO.lift(scope.Finished)
         select root).MapFail(error => {
             buffer.Dispose();
             return error;
         });

    private static Option<Activity> StartSpan(string operation) {
        Activity? prior = Activity.Current;
        Activity? started = s_activities.StartActivity(operation, ActivityKind.Internal, prior?.Context ?? default);
        Activity.Current = prior;
        if (started is { IsAllDataRequested: true })
            return Some(started);
        started?.Dispose();
        return None;
    }

    internal static void RecordMetrics(double gpuSeconds, double kernelSeconds, bool succeeded, string operation) {
        TagList tags = new() { { "operation", operation } };
        s_gpuDuration.Record(gpuSeconds, in tags);
        s_kernelDuration.Record(kernelSeconds, in tags);
        if (!succeeded)
            s_gpuFailures.Add(1, in tags);
    }

    // --- [CONTENT]

    private static UInt128 Contents(ImageSource source) =>
        source.Switch(
            frame: static held => TexturePool.Bounded(held.Data.Size).Map(_ => TexturePool.Digest(held.Data)).ThrowIfFail(),
            file: static file => TexturePool.Digest(file, new FileInfo(file.Path)));

    private IO<HashMap<UInt128, UInt128>> Identified(Seq<Node> nodes, FrameTextures frame) =>
        nodes.Choose(node => frame.Bound(node.Work).Map(texture => (node.Digest, Texture: texture))).Strict() switch {
            [] => IO.pure(HashMap<UInt128, UInt128>()),
            var bound =>
                (from pipeline in Pipelines.Kernel(typeof(PassEncoder).Assembly, "texture_digest")
                 from sums in use(IO.lift(() => Optional(Device.CreateBuffer((nuint)(bound.Count * Unsafe.SizeOf<UInt128>()), MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, bound.Count))))
                 from digests in IO.lift(Digested(pipeline.Value, bound.Map(static entry => entry.Texture), sums))
                 select toHashMap(bound.Map(static entry => entry.Digest).Zip(digests))).Bracket(),
        };

    private unsafe Fin<Seq<UInt128>> Digested(IMTLComputePipelineState pipeline, Seq<IMTLTexture> textures, IMTLBuffer sums) {
        using IMTLCommandBuffer? buffer = Queue.CommandBuffer();
        using IMTLComputeCommandEncoder? pass = buffer?.ComputeCommandEncoderDispatch(MTLDispatchType.Concurrent);
        if (buffer is null || pass is null)
            return Fault.Of(MetalReason.Refused, Device.Name);
        new Span<UInt128>((void*)sums.Contents, textures.Count).Clear();
        pass.SetComputePipelineState(pipeline);
        foreach ((int at, IMTLTexture texture) in textures.Index()) {
            pass.SetTexture(texture, 0);
            pass.SetBuffer(sums, (nuint)(at * sizeof(UInt128)), 0);
            pass.DispatchThreads(
                new MTLSize((nint)texture.Width, (nint)texture.Height, 1), new MTLSize((nint)pipeline.ThreadExecutionWidth, (nint)(pipeline.MaxTotalThreadsPerThreadgroup / pipeline.ThreadExecutionWidth), 1));
        }
        pass.EndEncoding();
        buffer.Commit();
        buffer.WaitUntilCompleted();
        return buffer.Status is MTLCommandBufferStatus.Completed ? toSeq(new ReadOnlySpan<UInt128>((void*)sums.Contents, textures.Count).ToArray()) : CommandStream.Refused(buffer);
    }

    // --- [READ_BACKS]

    public static IO<PixelFrame> Rendered(PixelPass pass, PixelExtent extent) =>
        from read in ReadBack(pass)
        from frame in IO.lift(Fault.Unless(read.Extent == extent, MetalReason.Mismatch, (read.Extent, extent))
            .Map(_ => new PixelFrame(default, extent, extent, block => read.Texels.Span.CopyTo(MemoryMarshal.Cast<float, Vector4>(block)))))
        select frame;

    public static IO<MeasuredValue> Measure(PixelPass pass, Measurement measurement) =>
        from read in ReadBack(new PixelPass.Measured(pass, measurement))
        from value in IO.lift(Statistics.Read(measurement, read.Texels.AsMemory2D(read.Extent.Height, read.Extent.Width)))
        select value;

    public static IO<ColorTransform> Bake(LutSpace space, int size, Func<PixelPass, PixelPass> chain, Gamut working, ColorEncoding target) =>
        from nodes in IO.lift(Fault.Unless(size >= 2, ImagingReason.Range, size).Map(_ => size * size * size))
        from extent in IO.lift(TexturePool.Folded(nodes))
        let linear = new ColorEncoding(working, new Transfer.Linear())
        let lattice = new PixelPass.Point(new PixelPass.Data(new ImageSource.Frame(Lattice(extent, size))), ColorTransform.Of([space.Back, space.Encoding.To(linear)]))
        from read in ReadBack(new PixelPass.Point(chain(lattice), linear.To(target)))
        from table in IO.lift(Lut3D.From(size, Samples(read.Texels[..nodes]), Vector3.Zero, Vector3.One))
        from shaper in space.Into.Steps.IsEmpty ? IO.pure(Seq<ColorTransform>()) : Shaper(space).Map(static curve => Seq(curve))
        select ColorTransform.Of(shaper.Add(new ColorTransform.Cube(table, LutInterpolation.Tetrahedral)));

    private static IO<ColorTransform> Shaper(LutSpace space) =>
        from ends in IO.lift(PixelExtent.Validated(2, 1))
        from bounds in ReadBack(new PixelPass.Point(Ramp(ends, Vector4.UnitW, Vector4.One), space.Back))
        from extent in IO.lift(PixelExtent.Validated(ShaperSide, ShaperSide))
        from curve in ReadBack(new PixelPass.Point(Ramp(extent, bounds.Texels.Span[0], bounds.Texels.Span[1]), space.Into))
        from table in IO.lift(Lut1D.From(Samples(curve.Texels), bounds.Texels.Span[0].AsVector3(), bounds.Texels.Span[1].AsVector3()))
        select (ColorTransform)new ColorTransform.ChannelCurve(table);

    private static IO<(PixelExtent Extent, ReadOnlyMemory<Vector4> Texels)> ReadBack(PixelPass pass) =>
        from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault))))
        from encoder in For(device)
        from read in (from buffer in use(encoder.Opened())
                      from root in encoder.Encoded(buffer, None, pass, new Output.ReadBack(), None)
                      from extent in IO.lift(PixelExtent.Validated((int)root.Width, (int)root.Height))
                      from shared in use(IO.lift(Optional(encoder.Device.CreateBuffer((nuint)extent.Width * (nuint)extent.Height * (nuint)Unsafe.SizeOf<Vector4>(), MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, extent))))
                      from texels in IO.lift(Committed(buffer, root, shared, extent))
                      select (Extent: extent, Texels: texels)).Bracket()
        select read;

    private static unsafe Fin<ReadOnlyMemory<Vector4>> Committed(MPSCommandBuffer buffer, IMTLTexture root, IMTLBuffer shared, PixelExtent extent) {
        using IMTLBlitCommandEncoder blit = buffer.BlitCommandEncoder;
        blit.CopyFromTexture(root, 0, 0, new MTLOrigin(0, 0, 0), new MTLSize(extent.Width, extent.Height, 1), shared, 0, (nuint)(extent.Width * sizeof(Vector4)), (nuint)extent.Width * (nuint)extent.Height * (nuint)sizeof(Vector4));
        blit.EndEncoding();
        buffer.Commit();
        buffer.WaitUntilCompleted();
        return buffer.Status is MTLCommandBufferStatus.Completed
            ? new ReadOnlyMemory<Vector4>(new ReadOnlySpan<Vector4>((void*)shared.Contents, extent.Width * extent.Height).ToArray())
            : CommandStream.Refused(buffer);
    }

    private static PixelPass.Data Ramp(PixelExtent extent, Vector4 low, Vector4 high) =>
        new(new ImageSource.Frame(new PixelFrame(default, extent, extent, block => {
            Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
            for (int x = 0; x < texels.Length; x++)
                texels[x] = Vector4.Lerp(low, high, (float)x / (texels.Length - 1));
        })));

    private static PixelFrame Lattice(PixelExtent extent, int size) =>
        new(default, extent, extent, block => {
            Span<Vector4> nodes = MemoryMarshal.Cast<float, Vector4>(block);
            nodes.Clear();
            for (int node = 0; node < size * size * size; node++)
                nodes[node] = new Vector4(node % size, node / size % size, node / (size * size), size - 1) / (size - 1);
        });

    private static ReadOnlyMemory<float> Samples(ReadOnlyMemory<Vector4> texels) {
        float[] samples = GC.AllocateUninitializedArray<float>(3 * texels.Length);
        MemoryMarshal.Cast<Vector4, float>(texels.Span).AsSpan2D(texels.Length, 4)[.., ..3].CopyTo(samples.AsSpan().AsSpan2D(texels.Length, 3));
        return samples;
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (s_gate) {
            ulong id = Device.RegistryId;
            if (!s_encoders.TryGetValue(id, out PassEncoder? active) || !ReferenceEquals(active, this))
                return;
            s_encoders.Remove(id);
        }

        Oidn.Dispose();
        Scalers.Dispose();
        Graphs.Dispose();
        MpsKernels.Dispose();
        Pipelines.Dispose();
        Textures.Dispose();
        if (Context.IsValueCreated)
            Context.Value.IfSucc(static context => context.Dispose());
        Queue.Dispose();
    }

    private static void Evict(IMTLDevice device) {
        lock (s_gate) {
            if (s_encoders.TryGetValue(device.RegistryId, out PassEncoder? evicted))
                evicted.Dispose();
        }
    }
}

internal sealed class CommandStream(IMTLCommandBuffer first, TextureLease lease) : MPSCommandBuffer(first) {
    private const long WatchdogBudget = 1L << 30;

    private readonly Atom<Seq<IMTLCommandBuffer>> _committed = Atom(Seq<IMTLCommandBuffer>());
    private readonly Atom<Seq<Memo<Fin<Unit>>>> _completions = Atom(Seq<Memo<Fin<Unit>>>());
    private Action? _onDrop;
    private long _spent;

    internal TextureLease Lease { get; } = lease;

    internal void OnDrop(Action action) => _onDrop = action;

    public override void Commit() {
        ignore(Lease.Began());
        base.Commit();
    }

    public override void CommitAndContinue() {
        IMTLCommandBuffer segment = RootCommandBuffer;
        ignore(_committed.Swap(held => held.Add(segment)));
        _spent = 0L;
        base.CommitAndContinue();
    }

    internal IMTLCommandBuffer First => _committed.Value.Head.IfNone(RootCommandBuffer);

    internal Unit Awaiting(Func<Fin<Unit>> completion) => ignore(_completions.Swap(held => held.Add(memo(completion))));

    internal Unit Spent(long workUnits) {
        if (_spent > 0L && _spent + workUnits > WatchdogBudget)
            CommitAndContinue();
        _spent += workUnits;
        return unit;
    }

    internal static Fin<Seq<MTLRegion>> Regions(nuint width, nuint height, long workUnits, MTLSize group) {
        long texels = WatchdogBudget / long.Max(workUnits, 1L);
        nint minimumRows = nint.Min((nint)height, group.Height);
        if (texels < (long)nint.Min((nint)width, group.Width) * minimumRows)
            return Fault.Of(MetalReason.Timeout, (workUnits, group.Width, group.Height));
        nint columns = nint.Min((nint)(texels / minimumRows), (nint)double.Sqrt(texels));
        nint wide = nint.Min((nint)width, nint.Max(group.Width, columns / group.Width * group.Width));
        nint tall = nint.Min((nint)height, nint.Max(group.Height, (nint)(texels / wide) / group.Height * group.Height));
        return toSeq(Range(0, (int)(((nint)height + tall - 1) / tall))).Bind(row => toSeq(Range(0, (int)(((nint)width + wide - 1) / wide))).Map(column =>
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
        if (disposing)
            ignore(Joined());
        if (Lease.Dropped(joined: disposing) && disposing)
            Interlocked.Exchange(ref _onDrop, value: null)?.Invoke();
        base.Dispose(disposing);
    }

    internal static Fault<MetalReason> Refused(IMTLCommandBuffer buffer) =>
        Fault.Of(MetalReason.Failed, buffer.Status, inner: Optional(buffer.Error).Map(static error => LanguageExt.Common.Error.New(new NSErrorException(error))));
}

internal sealed class CommandScope {
    private const int Pinned = int.MaxValue;

    private readonly Option<FrameTextures> _frame;
    private readonly PassGraph _graph;
    private readonly TextureLease _lease;
    private readonly string _operation;
    private readonly int _stages;
    private readonly Option<IProgress<double>> _progress;
    private Activity? _span;
    private IMTLSharedEvent? _signal;
    private volatile bool _abandoned;
    private HashMap<UInt128, MPSImage> _encoded = [];
    private Seq<MPSTemporaryImage> _held = [];

    internal CommandScope(
        PassEncoder encoder, CommandStream buffer, Option<FrameTextures> frame, PassGraph graph, string operation, int stages, Option<Activity> span, Option<IProgress<double>> progress) {
        Encoder = encoder;
        Buffer = buffer;
        _frame = frame;
        _graph = graph;
        _lease = buffer.Lease;
        _operation = operation;
        _stages = stages;
        _progress = progress;
        _span = span.ValueUnsafe();
        _signal = progress.Bind(_ => Optional(encoder.Device.CreateSharedEvent())).ValueUnsafe();
    }

    internal CommandStream Buffer { get; }
    internal PassEncoder Encoder { get; }

    // --- [IMAGES]

    internal IO<MPSImage> Image(PixelPass pass) => IO.lift(() => _encoded.Find(_graph.Digest(pass)).ToFin(Fault.Of(MetalReason.Missing, ShaderCalls.Named(pass))));

    internal IO<MPSTemporaryImage> Temporary(PixelExtent extent, int readers, int channels) =>
        IO.lift(TexturePool.Bounded(extent)).Map(bounded => TexturePool.Temporary(Buffer, bounded, readers, channels)).Owned(static image => {
            ignore(image.Free());
            image.Dispose();
        });

    internal IO<Unit> Dispatch(
        KernelDispatch dispatch, MPSImage destination, Seq<MPSImage> inputs, Option<IMTLBuffer> inputBuffer = default, Option<PixelExtent> codedExtent = default) =>
        Encoder.Pipelines.Kernel(dispatch.Library, dispatch.Function).Bind(pipeline => Dispatched(pipeline.Value, dispatch, destination, inputs, codedExtent, inputBuffer)).Bracket();

    // --- [NODES]

    internal IO<MPSImage> Encoded(Seq<Node> nodes, Output output) =>
        toSeq(nodes.Index()).Fold(
            IO.pure(Option<MPSImage>.None),
            (prior, entry) => prior.Bind(_ => Encoded(entry.Item, entry.Index, entry.Index == nodes.Count - 1 ? Some(output) : None, entry.Item.Inputs.Map(input => _encoded[input])).Map(static image => Some(image))))
            .Bind(static root => IO.lift(root.ToFin(Fault.Of(MetalReason.Missing, nameof(Node)))));

    internal Error Abandon(Error error) {
        _abandoned = true;
        if (Interlocked.Exchange(ref _span, value: null) is { } active) {
            active.Failed(error);
            active.Dispose();
        }
        Interlocked.Exchange(ref _signal, value: null)?.Dispose();
        return error;
    }

    internal void Drop() {
        _abandoned = true;
        Interlocked.Exchange(ref _span, value: null)?.Dispose();
        Interlocked.Exchange(ref _signal, value: null)?.Dispose();
    }

    internal Unit Finished() {
        TextureLease leased = _lease;
        IMTLCommandBuffer first = Buffer.First;
        string deviceName = Encoder.Device.Name;
        string op = _operation;
        int count = _stages;
        Buffer.AddScheduledHandler(_ => leased.Began());
        Buffer.AddCompletedHandler(done => {
            bool succeeded = done.Status is MTLCommandBufferStatus.Completed;
            leased.Completed(succeeded);
            if (!succeeded)
                _abandoned = true;
            double gpu = double.Max(done.GpuEndTime - first.GpuStartTime, 0d);
            double kernel = double.Max(done.KernelEndTime - first.KernelStartTime, 0d);
            PassEncoder.RecordMetrics(gpu, kernel, succeeded, op);
            if (Interlocked.Exchange(ref _span, value: null) is { } active) {
                active.SetTag("metal.device", deviceName).SetTag("metal.stages", count).SetTag("metal.gpu.duration_s", gpu).SetTag("metal.kernel.duration_s", kernel);
                if (!succeeded)
                    active.Failed(CommandStream.Refused(done));
                active.Dispose();
            }
            Interlocked.Exchange(ref _signal, value: null)?.Dispose();
        });
        return unit;
    }

    private IO<MPSImage> Encoded(Node node, int stage, Option<Output> output, Seq<MPSImage> inputs) =>
        from counts in IO.lift(() => Pin(inputs))
        from image in Encoded(node, output)
        from _ in IO.lift(() => Release(counts))
        from placed in IO.lift(() => Recorded(node.Digest, image, stage))
        select placed;

    private IO<MPSImage> Encoded(Node node, Option<Output> output) =>
        node.Work.Switch((Scope: this, Node: node, Output: output),
            frame: static (state, frame) => state.Scope.Bound(frame, nameof(Work.Frame), state.Output),
            guide: static (state, guide) => state.Scope.Bound(guide, guide.Role, state.Output),
            data: static (state, data) => state.Scope.Uploaded(state.Node.Digest, data.Source).Bind(static texture => texture.Wrap()).Bind(image => state.Scope.Placed(image, state.Output)),
            cached: static (state, cached) => cached.Texture.Wrap().Bind(image => state.Scope.Placed(image, state.Output)),
            fusedChain: static (state, chain) =>
                from source in state.Scope.Image(chain.Source)
                from extent in Extent(source)
                from destination in state.Scope.Destination(state.Node, state.Output, extent)
                from dispatched in state.Scope.Stitched(chain.Steps, source, destination)
                select destination,
            kernel: static (state, kernel) =>
                from textures in kernel.Textures.TraverseM(pass => state.Scope.Image(pass)).As()
                from extent in kernel.Extent.Match(Some: static stated => IO.pure(stated), None: () => Extent(textures[0]))
                from destination in state.Scope.Destination(state.Node, state.Output, extent)
                from dispatched in (from tables in kernel.Tables.TraverseM(table => state.Scope.Table(table)).As()
                                    from issued in state.Scope.EncodeKernel(kernel, extent, destination, textures + tables)
                                    select issued).Bracket()
                select destination,
            filtered: static (state, filtered) => state.Scope.Transform(
                state.Node, state.Output, filtered.Pass.Input, extent => Filters.Extent(filtered.Pass.Filter, extent),
                (source, destination) => Filters.Encode(state.Scope, filtered.Pass.Filter, source, destination)),
            measured: static (state, measured) => state.Scope.Transform(
                state.Node, state.Output, measured.Input, extent => Statistics.Extent(measured.Measurement, extent),
                (source, destination) => Statistics.Encode(state.Scope, measured.Measurement, source, destination)),
            convolved: static (state, convolved) => state.Scope.Transform(
                state.Node, state.Output, convolved.Pass.Input,
                (source, destination) => state.Scope.Image(convolved.Pass.Spread).Bind(spread => Fourier.Convolved(state.Scope, source, spread, convolved.Pass, destination))),
            spectrum: static (state, spectrum) =>
                from destination in state.Scope.Destination(state.Node, state.Output, Fourier.Layout(spectrum.Pass.Extent))
                from _ in Fourier.Generated(state.Scope, spectrum.Pass, destination)
                select destination,
            sorted: static (state, sorted) => state.Scope.Transform(
                state.Node, state.Output, sorted.Pass.Input, (source, destination) => Sorting.Sorted(state.Scope, sorted.Pass.Order, source, destination)),
            palettized: static (state, palettized) => state.Scope.Transform(
                state.Node, state.Output, palettized.Input, (source, destination) => CoreImagePasses.Palettized(state.Scope, palettized.Palette, palettized.Dither, source, destination)),
            glyphs: static (state, glyphs) =>
                from destination in state.Scope.Destination(state.Node, state.Output, glyphs.Extent)
                from _ in CoreImagePasses.Glyphs(state.Scope, glyphs.Field, destination)
                select destination,
            denoised: static (state, denoised) =>
                from image in state.Scope.Transform(
                    state.Node, state.Node.Key.Match(Some: static _ => None, None: () => state.Output), denoised.Pass.Input,
                    (source, destination) => Denoiser.Denoised(state.Scope, denoised.Pass, source, destination))
                from placed in state.Node.Key.Match(Some: _ => state.Scope.Placed(image, state.Output), None: () => IO.pure(image))
                select placed,
            upscaled: static (state, upscaled) => state.Scope.Transform(
                state.Node, state.Output, upscaled.Pass.Input, _ => upscaled.Pass.Extent, (source, destination) => Upscaling.Encode(state.Scope, upscaled.Pass, source, destination)));

    private IO<MPSImage> Transform(Node node, Option<Output> output, PixelPass input, Func<MPSImage, MPSImage, IO<Unit>> encode) => Transform(node, output, input, identity, encode);

    private IO<MPSImage> Transform(Node node, Option<Output> output, PixelPass input, Func<PixelExtent, PixelExtent> sized, Func<MPSImage, MPSImage, IO<Unit>> encode) =>
        from source in Image(input)
        from extent in Extent(source)
        from destination in Destination(node, output, sized(extent))
        from _ in encode(source, destination)
        select destination;

    private MPSImage Recorded(UInt128 digest, MPSImage image, int stage) {
        _encoded = _encoded.AddOrUpdate(digest, image);
        Signal(stage);
        return image;
    }

    private void Signal(int stage) {
        if (_signal is not { } shared || _progress.Case is not IProgress<double> reporter)
            return;
        ulong value = (ulong)(stage + 1);
        double fraction = (double)(stage + 1) / _stages;
        shared.NotifyListener(MTLSharedEventListener.SharedListener, value, (_, _) => {
            if (!_abandoned)
                reporter.Report(fraction);
        });
        Buffer.EncodeSignal(shared, value);
    }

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

    private Unit Read(MPSImage image) {
        if (image is MPSTemporaryImage temporary && !_held.Exists(pinned => ReferenceEquals(pinned, temporary)) && temporary.ReadCount > 0)
            temporary.ReadCount -= 1;
        return unit;
    }

    // --- [DESTINATIONS]

    private IO<MPSImage> Destination(Node node, Option<Output> output, PixelExtent extent) => Destination(node, output, new TensorImage(extent, 4));

    private IO<MPSImage> Destination(Node node, Option<Output> output, TensorImage shape) =>
        output.Match(
            Some: root => root.Switch((Scope: this, Node: node, Shape: shape),
                frame: static (state, frame) => Matched(frame.Target, state.Shape.Extent),
                readBack: static (state, _) => state.Scope.Leased(state.Node.Key.IfNone(TextureKey.Pass(state.Node.Digest)), state.Shape)),
            None: () => node.Key.Match(Some: key => Leased(key, shape), None: () => Temporary(shape.Extent, node.Readers, shape.Channels).Map(static image => (MPSImage)image)));

    private IO<MPSImage> Leased(TextureKey key, TensorImage shape) =>
        IO.lift(() => Encoder.Textures.Persistent(shape.Extent, shape.Channels).Map(texture => _lease.Made(key, texture))).Bind(static texture => texture.Wrap());

    private static IO<MPSImage> Matched(MPSImage target, PixelExtent extent) =>
        target.Colored.Bind(bound => IO.lift(Fault.Unless(bound == extent, MetalReason.Mismatch, (bound, extent)).Map(_ => target)));

    private IO<MPSImage> Bound(Work work, object subject, Option<Output> output) =>
        IO.lift(_frame.Bind(textures => textures.Bound(work)).ToFin(Fault.Of(MetalReason.Missing, subject))).Bind(static found => found.Wrap()).Bind(image => Placed(image, output));

    private IO<MPSImage> Placed(MPSImage image, Option<Output> output) =>
        output.Bind(static root => root.Switch<Option<MPSImage>>(frame: static frame => frame.Target, readBack: static _ => None)).Match(
            Some: target => image.Colored.Bind(extent => Matched(target, extent).Bind(_ => this.Copy(image, target, extent))).Map(_ => target),
            None: () => IO.pure(image));

    private static IO<PixelExtent> Extent(MPSImage image) => IO.lift(PixelExtent.Validated((int)image.Width, (int)image.Height));

    // --- [TEXTURES]

    private IO<IMTLTexture> Content(TextureKey key, IO<IMTLTexture> made) =>
        IO.lift(() => _lease.Found(key)).Bind(found => found.Match(Some: static texture => IO.pure(texture), None: () => made.Map(texture => _lease.Made(key, texture))));

    private IO<IMTLTexture> Uploaded(UInt128 digest, ImageSource source) =>
        Content(TextureKey.Pass(digest), source.Switch(Encoder.Textures,
            frame: static (textures, held) => IO.lift(() => textures.Uploaded(held.Data)),
            file: static (textures, file) => ImageDecoding.Read(file.Path, file.Layer).Bind(decoded => IO.lift(textures.Uploaded(decoded)))));

    internal IO<MPSImage> Table(PixelTable table) =>
        Content(new TextureKey(typeof(PixelTable), TexturePool.Digest(table)), IO.lift(() => Encoder.Textures.Uploaded(table))).Bind(static texture => texture.Wrap());

    private IO<Seq<(int Offset, MPSImage Image)>> Handles(Seq<Binding> bindings) => bindings.TraverseM(binding => Handle(binding.Source).Map(image => (binding.Offset, image))).As();

    private IO<MPSImage> Handle(TextureBinding source) =>
        source.Switch(this,
            pass: static (scope, held) => scope.Image(held.Source),
            texels: static (scope, texels) => scope.Content(new TextureKey(typeof(TextureBinding.Texels), TexturePool.Digest(texels)), IO.lift(() => scope.Encoder.Textures.Uploaded(texels))).Bind(static texture => texture.Wrap()),
            lattice: static (scope, lattice) => scope.Content(new TextureKey(typeof(TextureBinding.Lattice), TexturePool.Digest(lattice)), IO.lift(() => scope.Encoder.Textures.Uploaded(lattice))).Bind(static texture => texture.Wrap()),
            curve: static (scope, curve) => scope.Content(new TextureKey(typeof(TextureBinding.Curve), TexturePool.Digest(curve)), IO.lift(() => scope.Encoder.Textures.Uploaded(curve))).Bind(static texture => texture.Wrap()));

    // --- [ENCODING]

    private IO<Unit> Stitched(Seq<KernelDispatch> steps, MPSImage source, MPSImage destination) =>
        steps.Map(static step => step.Function) switch {
            var functions => Encoder.Pipelines.Run(functions).Bind(pipeline => Dispatched(
                pipeline.Value, steps.Fold(Parameters.Empty, static (parameters, step) => parameters.Record(step.Parameters)).Called(string.Join(' ', functions)),
                destination, [source])).Bracket(),
        };

    private IO<Unit> EncodeKernel(Work.Kernel kernel, PixelExtent extent, MPSImage destination, Seq<MPSImage> inputs) =>
        (kernel.Coded.Map(static coded => coded.Extent), kernel.Coded.Bind(static coded => coded.Resampling).Case) switch {
            (var coded, not null) when coded.Exists(held => held == extent) => inputs[0].Texture.PixelFormat == destination.Texture.PixelFormat
                ? this.Copy(inputs[0], destination, extent)
                : Dispatch(kernel.Dispatch with { WorkUnits = 1L }, destination, inputs),
            (var coded, (Seq<KernelDispatch> { IsEmpty: false } encode, Seq<KernelDispatch> decode)) =>
                from signal in Temporary(extent, 1, 4)
                from encoded in Stitched(encode, inputs[0], signal)
                from resized in Temporary(extent, 1, 4)
                from sampled in Dispatch(kernel.Dispatch, resized, [signal], codedExtent: coded)
                from decoded in Stitched(decode, resized, destination)
                select decoded,
            (var coded, _) => Dispatch(kernel.Dispatch, destination, inputs, codedExtent: coded),
        };

    private IO<Unit> Dispatched(
        IMTLComputePipelineState pipeline, KernelDispatch dispatch, MPSImage destination, Seq<MPSImage> textures, Option<PixelExtent> codedExtent = default, Option<IMTLBuffer> inputBuffer = default) =>
        (from pieces in IO.lift(Pieces(pipeline, dispatch, destination, codedExtent))
         from handles in Handles(dispatch.Parameters.Bindings)
         let length = (int.Max(dispatch.Parameters.Bytes.Length, Parameters.s_span) + Parameters.s_span - 1) / Parameters.s_span * Parameters.s_span
         from issued in IO.lift(Issued(dispatch.Function, pipeline, pieces, destination, textures, dispatch.Parameters.Bytes, length, handles, inputBuffer))
         select issued).Bracket();

    private static Fin<Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long WorkUnits)>> Pieces(
        IMTLComputePipelineState pipeline, KernelDispatch dispatch, MPSImage destination, Option<PixelExtent> codedExtent) =>
        new MTLSize((nint)pipeline.ThreadExecutionWidth, (nint)(pipeline.MaxTotalThreadsPerThreadgroup / pipeline.ThreadExecutionWidth), 1) switch {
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

    private static nuint PaddedLength(nuint extent, nint lanes) =>
        extent <= (nuint)lanes ? extent : (extent + (nuint)lanes - 1) / (nuint)lanes * (nuint)lanes;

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

    private Fin<Unit> Issued(
        string name, IMTLComputePipelineState pipeline, Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long WorkUnits)> pieces, MPSImage destination,
        Seq<MPSImage> textures, ImmutableArray<byte> parameters, int length, Seq<(int Offset, MPSImage Image)> handles, Option<IMTLBuffer> inputBuffer) {
        using SpanOwner<byte> bytes = SpanOwner<byte>.Allocate(length, AllocationMode.Clear);
        parameters.AsSpan().CopyTo(bytes.Span);
        foreach ((int offset, MPSImage image) in handles)
            BinaryPrimitives.WriteUInt64LittleEndian(bytes.Span[offset..], image.Texture.GpuResourceId.Impl);
        fixed (byte* start = bytes.Span) {
            nint address = (nint)start;
            return length <= 4096
                ? EncodePieces(name, pipeline, pieces, destination, textures, handles, inputBuffer, pass => pass.SetBytes(address, (nuint)length, 0))
                : Optional(Encoder.Device.CreateBuffer(address, (nuint)length, MTLResourceOptions.StorageModeShared))
                    .ToFin(Fault.Of(MetalReason.Refused, length))
                    .Map(arguments => {
                        using (arguments)
                            return EncodePieces(name, pipeline, pieces, destination, textures, handles, inputBuffer, pass => pass.SetBuffer(arguments, 0, 0));
                    });
        }
    }

    private Unit EncodePieces(
        string name, IMTLComputePipelineState pipeline, Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long WorkUnits)> pieces, MPSImage destination,
        Seq<MPSImage> textures, Seq<(int Offset, MPSImage Image)> handles, Option<IMTLBuffer> inputBuffer, Action<IMTLComputeCommandEncoder> bindParameters) {
        foreach ((ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long WorkUnits) piece in pieces) {
            ignore(Buffer.Spent(piece.WorkUnits));
            using IMTLComputeCommandEncoder pass = Buffer.ComputeCommandEncoder;
            pass.Label = name;
            pass.SetComputePipelineState(pipeline);
            pass.SetTexture(destination.Texture, 0);
            foreach ((int at, MPSImage image) in textures.Index())
                pass.SetTexture(image.Texture, (nuint)(at + 1));
            bindParameters(pass);
            fixed (byte* bound = piece.Bound.AsSpan())
                pass.SetBytes((nint)bound, (nuint)piece.Bound.Length, 1);
            if (inputBuffer.Case is IMTLBuffer input)
                pass.SetBuffer(input, 0, 2);
            foreach ((int _, MPSImage image) in handles)
                pass.UseResource(image.Texture, MTLResourceUsage.Read);
            pass.DispatchThreads(piece.Grid, piece.Group);
            pass.EndEncoding();
        }
        foreach (MPSImage image in (textures + handles.Map(static handle => handle.Image)).Distinct())
            Read(image);
        return unit;
    }
}
