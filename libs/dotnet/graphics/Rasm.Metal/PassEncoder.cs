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
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;
using TinyEXR;

namespace Rasm.Metal;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FrameTextures(IMTLTexture Read, IMTLTexture Write, FrozenDictionary<GuideRole, IMTLTexture> Guides) {
    public Option<UInt128> Content { get; init; }
    public FrozenDictionary<GuideRole, UInt128> GuideContents { get; init; } = FrozenDictionary<GuideRole, UInt128>.Empty;

    internal Option<(IMTLTexture Texture, Option<UInt128> Stamp)> Bound(Work.Supplied work)
        => work switch {
            Work.Frame => Some((Read, Content)),
            Work.Guide guide => Optional(Guides.GetValueOrDefault(guide.Role)).Map(texture =>
                (texture, GuideContents.TryGetValue(guide.Role, out UInt128 digest) ? Some(digest) : Option<UInt128>.None)),
        };
}

public sealed record FramePixels(PixelExtent Extent) {
    public Option<PixelFrame> Frame { get; init; }
    public HashMap<GuideRole, PixelFrame> Guides { get; init; }

    public static implicit operator FramePixels(PixelExtent extent) => new(extent);

    public static implicit operator FramePixels(PixelFrame frame) => new(frame.Extent) { Frame = frame };
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class PassEncoder : IDisposable {
    public const string InstrumentationName = "Rasm.Metal";

    private static readonly string? s_instrumentationVersion = typeof(PassEncoder).Assembly.GetName().Version?.ToString();
    private static readonly ActivitySource s_activities = new(InstrumentationName, s_instrumentationVersion);
    private static readonly Meter s_metrics = new(InstrumentationName, s_instrumentationVersion);
    private static readonly Histogram<double> s_gpuDuration = s_metrics.CreateHistogram<double>("metal.gpu.duration", "s");
    private static readonly Histogram<double> s_scheduleDuration = s_metrics.CreateHistogram<double>("metal.schedule.duration", "s");
    private static readonly Counter<long> s_gpuFailures = s_metrics.CreateCounter<long>("metal.gpu.failures");

    private static readonly Dictionary<ulong, PassEncoder> s_encoders = [];
    private static readonly Lock s_gate = new();

    private readonly HeldResource<IMTLCommandQueue> _digests;
    private bool _disposed;

    private PassEncoder(IMTLDevice device, IMTLCommandQueue queue) {
        Device = device;
        Queue = queue;
        _digests = new HeldResource<IMTLCommandQueue>(() => Optional(device.CreateCommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)));
        Pipelines = new PipelineCache(device);
        Textures = new TexturePool(device);
        MpsKernels = new MpsKernelCache(device);
        Graphs = new GraphCache(device);
        Scalers = new ScalerCache(device);
        Context = new HeldResource<CIContext>(() => CoreImageRendering.Context(queue));
        Oidn = new OidnDevice(queue);
    }

    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue { get; }
    internal PipelineCache Pipelines { get; }
    public TexturePool Textures { get; }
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

    public IO<MPSCommandBuffer> Encode(PixelPass pass, FrameTextures frame, Option<IProgress<double>> progress = default, Seq<PixelPass.Measured> readings = default)
        => (from buffer in Opened()
            from _ in Encoded(buffer, Some(frame), pass, progress, None, readings.Distinct().Strict())
            select (MPSCommandBuffer)buffer).Bracket();

    public static IO<Unit> Completed(IMTLCommandBuffer command)
        => IO.liftAsync(environment => {
            Task<Fin<Unit>> completion = CommandStream.CompletionAsync(command);
            command.Commit();
            return completion.WaitAsync(environment.Token);
        }).Bind(static outcome => IO.lift(outcome));

    public static Fin<HashMap<PixelPass.Measured, MeasuredValue>> Measured(MPSCommandBuffer encoded)
        => encoded switch {
            CommandStream stream => stream.Measured(),
            _ => Fault.Of(MetalReason.Missing, encoded.GetType()),
        };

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
                return new CommandStream(first, new PoolClaim(Textures), () => ignore(ReleaseStream()));
        });
    }

    private IO<IMTLTexture> Encoded(
        CommandStream buffer, Option<FrameTextures> frame, PixelPass pass, Option<IProgress<double>> progress, Option<FramePixels> supplied, Seq<PixelPass.Measured> readings)
        => (from graph in IO.lift(() => new PassGraph(Contents, supplied))
            from identified in frame.Match(Some: _ => IO.lift(() => graph.Identified(pass, readings)), None: static () => IO.pure(Seq<(Node Node, bool Required)>()))
            let bound = identified.Choose(entry =>
                from textures in frame
                from input in Optional(entry.Node.Work as Work.Supplied)
                from plane in textures.Bound(input)
                select (entry.Node.Digest, plane.Texture, plane.Stamp, entry.Required)).Strict()
            from valid in bound.Filter(static entry => entry.Required).Find(entry => !entry.Texture.Supports(Device, MTLTextureUsage.ShaderRead)).Match(
                Some: static entry => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, (entry.Texture.Label, entry.Texture.TextureType, entry.Texture.StorageMode, entry.Texture.Usage))),
                None: static () => IO.pure(unit))
            let known = toHashMap(bound.Choose(static entry => entry.Stamp.Map(value => (entry.Digest, value))))
            let missing = toSeq(bound.Where(static entry => entry.Required && entry.Stamp.IsNone).GroupBy(static entry => entry.Texture.Handle)
                .Select(static repeats => (Keys: toSeq(repeats.Select(static item => item.Digest)).Strict(), repeats.First().Texture))).Strict()
            from contents in missing.IsEmpty ? IO.pure(known) : Digested(missing).Map(digests => known + digests)
            from observed in IO.lift(() => buffer.Claim.Observe(contents))
            from nodes in IO.lift(graph.Compiled(pass, contents, buffer.Claim.Found, readings))
            let operation = JsonNamingPolicy.SnakeCaseLower.ConvertName(frame.IsSome ? nameof(Work.Frame) : nameof(ReadBack))
            from scope in IO.lift(() => {
                buffer.Label = operation;
                CommandScope opened = new(this, buffer, frame, graph, operation, nodes.Count, StartSpan(operation), progress);
                buffer.OnDrop(opened.Drop);
                return opened;
            })
            from root in (from image in scope.Encoded(nodes, pass)
                          from read in readings.MapM(reading => Measured(scope, buffer, reading))
                          select image.Texture).Bracket().MapFail(scope.Abandon)
            from released in IO.lift(scope.ReleaseTemporaries)
            from joined in buffer.Joined().MapFail(scope.Abandon)
            from _ in IO.lift(() => scope.Finished(root).MapFail(scope.Abandon))
            select root).MapFail(error => {
                buffer.Dispose();
                return error;
            });

    private static IO<Unit> Measured(CommandScope scope, CommandStream buffer, PixelPass.Measured reading)
        => scope.Image(reading).Bind(image => IO.lift(() => buffer.Reading(reading, image.Texture)));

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

    private unsafe IO<HashMap<UInt128, UInt128>> Digested(Seq<(Seq<UInt128> Keys, IMTLTexture Texture)> bound)
        => (from queue in IO.lift(() => _digests.Value)
            from pipeline in use(IO.lift(() => Pipelines.Kernel(typeof(PassEncoder).Assembly, "texture_digest")))
            from sums in use(IO.lift(() => Optional(Device.CreateBuffer((nuint)(bound.Count * Unsafe.SizeOf<UInt128>()), MTLResourceOptions.StorageModeShared))
                .ToFin(Fault.Of(MetalReason.Refused, bound.Count))))
            from buffer in use(IO.lift(() => Optional(queue.CommandBuffer()).ToFin(Fault.Of(MetalReason.Refused, Device.Name))))
            from pass in use(IO.lift(() => Optional(buffer.ComputeCommandEncoderDispatch(MTLDispatchType.Concurrent)).ToFin(Fault.Of(MetalReason.Refused, Device.Name))))
            from dispatched in IO.lift(() => {
                new Span<UInt128>((void*)sums.Contents, bound.Count).Clear();

                IMTLComputePipelineState state = pipeline.Value;
                pass.SetComputePipelineState(state);
                MTLSize threadgroup = new((nint)state.ThreadExecutionWidth, (nint)(state.MaxTotalThreadsPerThreadgroup / state.ThreadExecutionWidth), 1);
                bound.AsIterable().Iter((entry, at) => {
                    pass.SetTexture(entry.Texture, 0);
                    pass.SetBuffer(sums, (nuint)(at * Unsafe.SizeOf<UInt128>()), 0);
                    pass.DispatchThreads(new MTLSize((nint)entry.Texture.Width, (nint)entry.Texture.Height, 1), threadgroup);
                });
                pass.EndEncoding();
                return unit;
            })
            from done in Completed(buffer)
            select toHashMap(bound.Map((entry, index) => {
                UInt128 digest = ((UInt128*)sums.Contents)[index];
                return entry.Keys.Map(key => (key, digest));
            }).Flatten())).Bracket();

    // --- [READ_BACKS]

    public static IO<PixelFrame> Rendered(PixelPass pass, FramePixels frame)
        => ReadBack(pass, frame).Bind(read => IO.lift(Fault.Unless(read.Extent == frame.Extent, MetalReason.Mismatch, (read.Extent, frame.Extent)).Map(_ => read)));

    public static IO<MeasuredValue> Measure(PixelPass pass, Measurement measurement)
        => ReadBack(new PixelPass.Measured(pass, measurement), None).Bind(read => IO.lift(() => Statistics.Read(measurement, read.View)));

    public static IO<ColorTransform> Bake(LutSpace space, int size, Func<PixelPass, PixelPass> chain, Gamut working, ColorEncoding target)
        => from nodes in IO.lift(Nodes(size))
           from extent in IO.lift(TexturePool.Folded(nodes))
           let linear = new ColorEncoding(working, new Transfer.Linear())
           let cube = Computed(extent, nodes, index => {
               (int blue, int plane) = int.DivRem(index, size * size);
               (int green, int red) = int.DivRem(plane, size);
               return new Vector4(red, green, blue, size - 1) / (size - 1);
           })
           let lattice = new PixelPass.Point(cube, ColorTransform.Of([space.Back, space.Encoding.To(linear)]))
           from read in ReadBack(new PixelPass.Point(chain(lattice), linear.To(target)), None)
           from table in IO.lift(Lut3D.From(size, Samples(read, nodes), Vector3.Zero, Vector3.One))
           from shaper in space.Into.Steps.IsEmpty ? IO.pure(Seq<ColorTransform>()) : Shaper(space).Map(static curve => Seq(curve))
           select ColorTransform.Of(shaper.Add(new ColorTransform.Cube(table, LutInterpolation.Tetrahedral)));

    private static Fin<int> Nodes(int size)
        => size < 2 ? Fault.Of(ImagingReason.Range, size)
        : (Int128)size * size * size is var count && count <= (long)TexturePool.MaximumExtent * TexturePool.MaximumExtent ? (int)count
        : Fault.Of(MetalReason.Oversize, (size, count));

    private static IO<ColorTransform> Shaper(LutSpace space)
        => from bounds in ReadBack(new PixelPass.Point(Ramp(Statistics.Bounds, Vector4.UnitW, Vector4.One), space.Back), None)
           from extent in IO.lift(TexturePool.Folded(ushort.MaxValue + 1))
           let low = bounds.View.Span[0, 0]
           let high = bounds.View.Span[0, 1]
           from curve in ReadBack(new PixelPass.Point(Ramp(extent, low, high), space.Into), None)
           from table in IO.lift(Lut1D.From(Samples(curve, extent.Width * extent.Height), low.AsVector3(), high.AsVector3()))
           select (ColorTransform)new ColorTransform.ChannelCurve(table);

    private static IO<PixelFrame> ReadBack(PixelPass pass, Option<FramePixels> supplied)
        => from device in IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault))))
           from encoder in For(device)
           from read in (from buffer in use(encoder.Opened())
                         from root in encoder.Encoded(buffer, None, pass, None, supplied, [])
                         from extent in IO.lift(PixelExtent.Validated((int)root.Width, (int)root.Height))
                         from shared in use(IO.lift(Optional(encoder.Device.CreateBuffer((nuint)extent.Width * (nuint)extent.Height * (nuint)Unsafe.SizeOf<Vector4>(), MTLResourceOptions.StorageModeShared)).ToFin(Fault.Of(MetalReason.Refused, extent))))
                         from copied in IO.lift(() => buffer.Copied(root, shared, extent))
                         from done in Completed(buffer)
                         select CommandStream.Framed(shared, extent, pass.Content)).Bracket()
           select read;

    private static PixelPass Ramp(PixelExtent extent, Vector4 low, Vector4 high) {
        int count = extent.Width * extent.Height;
        return Computed(extent, count, index => Vector4.Lerp(low, high, (float)index / (count - 1)));
    }

    private static unsafe PixelPass Computed(PixelExtent extent, int count, Func<int, Vector4> sample)
        => PixelPass.Of(new PixelFrame(default, extent, extent, new PixelContent.Values(), block => {
            block[(4 * count)..].Clear();
            fixed (float* start = block)
                ParallelHelper.For(0, count, new Placed((Vector4*)start, sample));
        }));

    private readonly unsafe struct Placed(Vector4* destination, Func<int, Vector4> sample) : IAction {
        public void Invoke(int i) => destination[i] = sample(i);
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
        _digests.Dispose();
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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Baking {
    extension(EffectLut lut) {
        public IO<ColorTransform> Baked(EffectGraph graph) => PassEncoder.Bake(lut.Space(graph.Start.Working), lut.Size, graph.Colored, graph.Start.Working, lut.Target);
    }
}
