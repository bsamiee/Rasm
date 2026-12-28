using System.Collections.Concurrent;
using System.ComponentModel;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Drawing;
using System.Runtime.CompilerServices;
using System.Text.Json;
using BitFaster.Caching;
using Foundation;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Video;
using Rasm.Metal.Commands;
using Rasm.Metal.Frames;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GpuSupport {
    [Description("Largest picture a renderer draws. A texture may be larger on some GPUs")]
    public required PixelExtent Largest { get; init; }

    [Description("Whether the renderer was given a denoiser, which no GPU brings by itself")]
    public bool Denoising { get; internal init; }

    [Description("Enlargement of one picture on its own")]
    public required Option<(float Least, float Most)> SpatialScaling { get; init; }

    [Description("Enlargement of a moving view from its depth and motion")]
    public required Option<(float Least, float Most)> TemporalScaling { get; init; }

    [Description("Enlargement of a noisy moving view that is cleaned on the way")]
    public required Option<(float Least, float Most)> DenoisedScaling { get; init; }

    [Description("Whether a frame can be made between two others")]
    public required bool FrameInterpolation { get; init; }

    [Description("What a renderer on this GPU can run, asked without opening one. A GPU no renderer runs on is refused")]
    public static Fin<GpuSupport> Of(IMTLDevice device)
        => from runs in Fault.Unless(device.SupportsFamily(MTLGpuFamily.Metal4), MetalReason.Unsupported, device.Name)
           from largest in PixelExtent.Validated(TexturePool.MaximumExtent, TexturePool.MaximumExtent)
           let read = Read(device)
           select new GpuSupport {
               Largest = largest, SpatialScaling = Within(read.enlargement), TemporalScaling = Within(read.temporal_enlargement), DenoisedScaling = Within(read.denoised_enlargement),
               FrameInterpolation = read.interpolation.metal3 is not 0u,
           };

    private static unsafe reconstruction_support Read(IMTLDevice device) => NativeMethods.reconstruction_support_read((void*)(nint)device.Handle);

    private static Option<(float Least, float Most)> Within(reconstruction_effect_support read) => read.metal3 is 0u ? None : Some((read.least_enlargement, read.most_enlargement));

    internal Fin<Unit> Accepts(Picture step)
        => step switch {
            Picture.Denoised => Fault.Unless(Denoising, MetalReason.NoDenoiser, nameof(Denoise)),
            Picture.Reconstructed { Method: var method } => Fault.Unless(method switch {
                ViewReconstruction.Spatial => SpatialScaling.IsSome,
                ViewReconstruction.Temporal { Guides.IsSome: var cleaned } => (cleaned ? DenoisedScaling : TemporalScaling).IsSome,
                ViewReconstruction.Interpolated => FrameInterpolation,
                ViewReconstruction.Refined or ViewReconstruction.Accumulated => true,
            }, MetalReason.Unsupported, method.GetType().Name),
            _ => unit,
        };
}

public sealed class MetalRenderer : IRenderer, IDisposable {
    private sealed class SharedDevice : IDisposable {
        private readonly ConcurrentDictionary<(Type Kind, object Key), IDisposable> _opened = new();
        private readonly HeldResource<IMTL4CommandQueue> _nativeQueue;

        internal IMTLCommandQueue Queue { get; }
        internal PacedQueue Paced { get; } = new();
        internal PipelineCache Pipelines { get; }
        internal TexturePool Textures { get; }
        internal MpsKernelCache MpsKernels { get; }

        internal SharedDevice(IMTLDevice device) {
            Queue = Optional(device.CreateCommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)).ThrowIfFail();
            Pipelines = new PipelineCache(device);
            Textures = new TexturePool(device);
            MpsKernels = new MpsKernelCache(device);
            _nativeQueue = new HeldResource<IMTL4CommandQueue>(() => Optional(device.CreateMTL4CommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)));
        }

        internal Fin<T> Opened<T>(object key, Func<IMTL4CommandQueue, Fin<T>> open) where T : class, IDisposable
            => ((HeldResource<T>)_opened.GetOrAdd((typeof(T), key), static (_, make) => new HeldResource<T>(make), () => _nativeQueue.Value.Bind(open))).Value;

        public void Dispose() {
            using NSAutoreleasePool pool = new();
            _ = (toSeq(_opened.Values) + Seq<IDisposable>(_nativeQueue, MpsKernels, Pipelines, Textures, Queue))
                .Map(static owned => Try.lift(owned.Dispose).Run()).Strict().Traverse(identity).As().ThrowIfFail();
        }
    }

    private sealed class Owned(Lifetime<SharedDevice> shared, HeldResource<IDenoiser> denoiser) : IDisposable {
        public void Dispose()
            => _ = (Try.lift(denoiser.Dispose).Run(), Try.lift(shared.Dispose).Run()).Apply(static (_, _) => unit).As().ThrowIfFail();
    }

    private sealed record KeptGraph(Seq<KernelResource> Readings, PictureGraph Graph);

    public const string InstrumentationName = "Rasm.Metal";

    private static readonly string? s_instrumentationVersion = typeof(MetalRenderer).Assembly.GetName().Version?.ToString();
    private static readonly ActivitySource s_activities = new(InstrumentationName, s_instrumentationVersion);
    private static readonly Meter s_metrics = new(InstrumentationName, s_instrumentationVersion);
    private static readonly Histogram<double> s_gpuDuration = s_metrics.CreateHistogram<double>("metal.gpu.duration", "s");
    private static readonly Histogram<double> s_scheduleDuration = s_metrics.CreateHistogram<double>("metal.schedule.duration", "s");
    private static readonly Counter<long> s_gpuFailures = s_metrics.CreateCounter<long>("metal.gpu.failures");

    private static readonly SingletonCache<ulong, SharedDevice> s_devices = new();
    private static readonly Lock s_opening = new();

    private readonly SharedDevice _shared;
    private readonly Option<Func<IMTLDevice, Fin<IDenoiser>>> _denoising;
    private readonly HeldResource<IDenoiser> _denoiser;
    private readonly Scoped<Owned> _owned;
    private readonly ConditionalWeakTable<object, KeptGraph> _graphs = [];

    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue => _shared.Queue;
    public TexturePool Textures => _shared.Textures;

    [Description("Draws pictures into render passes of the caller's own")]
    public FramePresenter Presenter => new(_shared.Pipelines, _shared.Textures);

    public GpuSupport Support { get; }
    public PixelExtent Largest => Support.Largest;

    [Description("Pixels to render for a moving view, rounded up so that no side is enlarged past what this GPU allows. An enlargement of 3 renders a third of each side")]
    public unsafe Fin<PixelExtent> RenderExtent(PixelExtent output, float enlargement) {
        reconstruction_size size = NativeMethods.reconstruction_render_size((void*)(nint)Device.Handle, new() { width = (uint)output.Width, height = (uint)output.Height }, enlargement);
        return PixelExtent.Validated((int)size.width, (int)size.height);
    }

    [Description("Pace of renders and measurements. A frame states its own")]
    public WorkPace Pace { get; }

    [Description("Compiled pipelines of the graphics library this renderer draws with. State a file a product ships through With, on top of these")]
    public PipelineFiles Pipelines { get; }

    internal MpsKernelCache MpsKernels => _shared.MpsKernels;
    internal Fin<IDenoiser> Denoiser => _denoiser.Value;

    public Fin<EffectReach> Reach(GuidePrefilter prefilter) => Denoiser.Bind(held => held.Reach(prefilter));

    public Fin<EffectReach> Reach(PictureStep step)
        => step switch {
            ImageFilter filter => Filtering.Reach(filter),
            QuantizationScheme scheme => QuantizationKernels.Reach(scheme),
        };

    private MetalRenderer(
        IMTLDevice device, Lifetime<SharedDevice> shared, GpuSupport support, WorkPace pace, PipelineFiles pipelines, Option<Func<IMTLDevice, Fin<IDenoiser>>> denoising) {
        (Device, Pace, Pipelines, Support, _shared, _denoising) = (device, pace, pipelines, support with { Denoising = denoising.IsSome }, shared.Value, denoising);
        _denoiser = new HeldResource<IDenoiser>(() => denoising.ToFin(Fault.Of(MetalReason.NoDenoiser, nameof(Denoise))).Bind(open => open(device)));
        _owned = new Scoped<Owned>(new Owned(shared, _denoiser));
    }

    // --- [OWNERSHIP]

    [Description("A renderer of the caller's own on the default GPU")]
    public static IO<MetalRenderer> Default
        => IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault)))).Bind(For);

    [Description("A renderer of the caller's own on this GPU. Renderers on one GPU share its queue, pipelines and textures, which close with the last of them, so hold one for as long as you draw")]
    public static IO<MetalRenderer> For(IMTLDevice device)
        => On(device, WorkPace.Shared, new PipelineFiles { Folder = Path.Join(PipelineArchive.Folder().FullName, nameof(GraphicsSession)) }, None);

    [Description("Another renderer on the same GPU, with a denoiser of its own that opens at its first use, another pace or other compiled pipelines. What is left out is as here")]
    public IO<MetalRenderer> With(Func<IMTLDevice, Fin<IDenoiser>>? denoiser = null, WorkPace? pace = null, PipelineFiles? pipelines = null)
        => IO.lift(Held).Using(_ => On(Device, pace ?? Pace, pipelines ?? Pipelines, Optional(denoiser) || _denoising), static held => IO.lift(held.Dispose));

    private static IO<MetalRenderer> On(IMTLDevice device, WorkPace pace, PipelineFiles pipelines, Option<Func<IMTLDevice, Fin<IDenoiser>>> denoising)
        => IO.lift(() => GpuSupport.Of(device).Map(support => {
            lock (s_opening)
                return new MetalRenderer(device, s_devices.Acquire(device.RegistryId, _ => new SharedDevice(device)), support, pace, pipelines, denoising);
        }));

    [Description("What a package keeps on this GPU: opened once for each key on the queue its native library is to use, and closed after the last renderer")]
    public Fin<T> Opened<TKey, T>(TKey key, Func<IMTL4CommandQueue, Fin<T>> open) where TKey : notnull where T : class, IDisposable
        => Held().Bind(held => {
            using (held)
                return _shared.Opened(key, open);
        });

    private Fin<Lifetime<Owned>> Held()
        => _owned.TryCreateLifetime(out Lifetime<Owned>? held) ? held : Error.New(new ObjectDisposedException(nameof(MetalRenderer)));

    [Description("Closes this renderer to new work. What it has submitted runs to its end")]
    public void Dispose() => _owned.Dispose();

    // --- [FRAMES]

    [Description("Whether this renderer can draw the picture, found before anything is recorded")]
    public Fin<Unit> Accepts(Picture picture) => Graph(picture, [], None).Map(static _ => unit);

    [Description("Draws a picture into a caller's textures and returns once the work is committed, in order with a Metal 4 queue where the frame states one. Refused, failed or cancelled before that, the target keeps what it held")]
    public IO<Submission> Submit(Picture picture, FrameTextures frame, Seq<KernelResource> readings = default, Option<IProgress<double>> progress = default)
        => Ordered(frame, (stream, order) => Encoded(stream, Some(order), picture, progress, None, readings.Distinct().Strict()).Map(static _ => unit));

    [Description("Runs a kernel or a plan for what it writes into textures and buffers its caller holds, in order with a Metal 4 queue where one is stated. Without an order it goes at the pace of this renderer")]
    public IO<Submission> Submit(KernelRun run, FrameOrder? order = null) => Ordered(order ?? Paced(), (stream, stated) => Encoded(stream, stated, run));

    [Description("Makes ready all that a picture needs in a host's commands, away from the calling thread: compiles and measures its steps and loads its files and tables. It draws nothing. Call it while a scene loads, when the picture changes, and where a frame is refused, as one of another size can take other steps. What no commands of a host can take is refused here too, and is submitted instead")]
    public IO<Unit> Prepare(Picture picture, FrameTextures frame)
        => Rehearsed(frame with { Settled = false }, (stream, order) => Encoded(stream, Some(order), picture, None, None, []).Map(static _ => unit));

    [Description("Makes ready all that a run needs in a host's commands, as for a picture. What its caller holds keeps its content")]
    public IO<Unit> Prepare(KernelRun run, FrameOrder? order = null) => Rehearsed(order ?? Paced(), (stream, stated) => Encoded(stream, stated, run));

    [Description("Records a picture into a host's own Metal 3 command buffer, after what it holds and with no encoder of the host open. It commits nothing and never waits: a step that was not prepared, or needs a command of its own, is refused by name. The target then keeps what it held, and the host can go on with its frame. What the picture reads is held until the buffer ends or is disposed of without having been committed. "
        + "A history starts afresh where its last frame stands in a buffer neither enqueued nor committed by now, as that one counts as dropped. A Metal 4 host submits the picture and states its queue in the frame")]
    public Fin<Unit> Encode(Picture picture, FrameTextures frame, IMTLCommandBuffer commands)
        => Lent(frame with { Settled = false }, commands, (stream, order) => Encoded(stream, Some(order), picture, None, None, []).Map(static _ => unit));

    [Description("Records a run into a host's own Metal 3 command buffer, as for a picture, so it can write into the textures and buffers of the host in the middle of its frame. A run of several steps refused at a later one keeps what the earlier ones wrote")]
    public Fin<Unit> Encode(KernelRun run, IMTLCommandBuffer commands, FrameOrder? order = null) => Lent(order ?? Paced(), commands, (stream, stated) => Encoded(stream, stated, run));

    [Description("Copies a texture into another on this GPU, converted to that one's format and color")]
    public IO<Submission> Copy(FrameTexture source, FrameTexture destination, Option<Rectangle> region = default,
        Option<(PixelContent Source, PixelContent Destination)> color = default)
        => Submitted(WorkPace.Frame, stream => IO.lift(() =>
            from read in source.Kept(stream.Resources)
            from written in destination.Kept(stream.Resources)
            from transfer in stream.Transfer(source.Texture, destination.Texture, region, color)
            select transfer).Bind(static transfer => transfer));

    // --- [ORDER]

    private FrameOrder Paced() => new() { Pace = Pace };

    private IO<Submission> Ordered(FrameOrder order, Func<CommandStream, FrameOrder, IO<Unit>> encode)
        => (from ordered in IO.lift(() => order.Ordered(Device))
            from ended in use(() => ordered, static held => IO.lift(held.Raised))
            from submission in Submitted(ordered.Pace, stream => encode(stream, ordered))
            from followed in IO.lift(ordered.Followed)
            select submission).BracketFail();

    private IO<Unit> Rehearsed(FrameOrder order, Func<CommandStream, FrameOrder, IO<Unit>> encode)
        => Away((from stream in Streamed(order.Pace, CommandPurpose.Rehearsal)
                 from encoded in encode(stream, order.Apart)
                 from written in IO.lift(stream.Written)
                 select unit).Bracket());

    private Fin<Unit> Lent(FrameOrder order, IMTLCommandBuffer commands, Func<CommandStream, FrameOrder, IO<Unit>> encode) {
        using NSAutoreleasePool pool = new();
        return (from ended in use(() => order, static held => IO.lift(held.Raised))
                from matched in IO.lift(() => Fault.Unless(commands.Device.RegistryId == Device.RegistryId, MetalReason.Mismatch, commands.Device.Name))
                from open in IO.lift(() => Fault.Unless(commands.Status is MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued, MetalReason.Refused, commands.Status))
                from retains in IO.lift(() => Fault.Unless(commands.RetainedReferences, MetalReason.Unsupported, nameof(commands.RetainedReferences)))
                from unqueued in IO.lift(() => Fault.Unless(order.Queue.IsNone, MetalReason.Unsupported, nameof(order.Queue)))
                from recorded in (from stream in Streamed(order.Pace, CommandPurpose.Lent, Some(commands))
                                  from encoded in encode(stream, order)
                                  from handed in IO.lift(stream.Handed)
                                  select unit).Bracket()
                select unit).BracketFail().RunSafe();
    }

    private IO<Submission> Submitted(WorkPace pace, Func<CommandStream, IO<Unit>> encode)
        => Paced(pace, (from stream in Streamed(pace)
                        from encoded in encode(stream)
                        from submission in Submission.Of(stream)
                        select submission).BracketFail());

    private IO<Unit> Finished(WorkPace pace, Func<CommandStream, IO<Unit>> encode)
        => (from submission in use(Submitted(pace, encode))
            from done in submission.Completed
            select done).Bracket();

    private static IO<T> Paced<T>(WorkPace pace, IO<T> work) => pace.Share < 1d ? Away(work) : work;

    private static IO<T> Away<T>(IO<T> work) => IO.liftAsync(environment => Task.Run(() => work.RunAsync(environment).AsTask(), environment.Token));

    private IO<CommandStream> Streamed(WorkPace pace, CommandPurpose purpose = CommandPurpose.Own, Option<IMTLCommandBuffer> lent = default)
        => use(IO.lift(environment => Started(pace, purpose, lent, environment.Token)));

    private Fin<CommandStream> Started(WorkPace pace, CommandPurpose purpose, Option<IMTLCommandBuffer> lent, CancellationToken cancellation)
        => Held().Bind(held => Try.lift(() => {
            using NSAutoreleasePool pool = new();
            return lent.Map(Fin.Succ).IfNone(() => CommandStream.Opened(Queue)).Map(first => {
                using IDisposable? opened = lent.IsSome ? null : first;
                return new CommandStream(first, new CommandResources(Textures, held.Dispose), _shared.Pipelines, _shared.Paced, pace, purpose, cancellation);
            });
        }).Run().MapFail(error => fun(held.Dispose)().Return(error)));

    private IO<IMTLTexture> Encoded(
        CommandStream buffer, Option<FrameOrder> order, Picture pass, Option<IProgress<double>> progress, Option<FramePixels> supplied, Seq<KernelResource> readings)
        => Encoded(buffer, order, pass, progress, supplied, readings, order.IsSome ? nameof(Picture.Frame) : nameof(Rendered), scope =>
            from texture in pass.Content is PixelContent.Values { Whole: true } ? scope.Texture(pass) : scope.Image(pass).Map(static image => image.Texture)
            from read in readings.IterM(scope.Read)
            select texture, static texture => Some(texture));

    private IO<Unit> Encoded(CommandStream buffer, FrameOrder order, KernelRun run)
        => Encoded(buffer, Some(order), run, None, None, [], nameof(KernelRun), static _ => unitIO, static _ => None);

    private IO<T> Encoded<T>(
        CommandStream buffer, Option<FrameOrder> order, GraphItem root, Option<IProgress<double>> progress, Option<FramePixels> supplied, Seq<KernelResource> readings,
        string name, Func<CommandScope, IO<T>> made, Func<T, Option<IMTLTexture>> drawn, Option<GraphicsStream> coding = default)
        => from graph in IO.lift(() => Graph(root, readings, supplied))
           from own in IO.lift(coding.Traverse(stream => graph.Digest(root).Map(digest => (Digest: digest, Stream: stream))).As())
           from played in graph.Replays.Filter(row => !own.Exists(held => held.Digest == row.Digest)).IterM(row => Decoded(buffer, row.Picture, row.Frame, row.Digest, supplied))
           let bound = order.Bind(static held => held.Textures).ToSeq().Bind(textures => graph.Identified().Choose(entry =>
               Optional(entry.Node.Work as Work.Supplied).Bind(textures.Bound)
                   .Map(plane => (entry.Node.Digest, Plane: plane, Read: textures.Settled && entry.Required && plane.Digest.IsNone)))).Strict()
           from hashed in toSeq(bound.Filter(static entry => entry.Read).Map(static entry => entry.Plane.Texture).DistinctBy(static texture => texture.Handle))
               .MapM(texture => Digest(texture).Map(digest => (texture.Handle, digest)))
           let digests = toHashMap(hashed)
           let contents = toHashMap(bound.Choose(entry => (entry.Plane.Digest || digests.Find(entry.Plane.Texture.Handle)).Map(digest => (entry.Digest, digest))))
           from observed in IO.lift(() => buffer.Resources.Observe(contents))
           let nodes = graph.Compiled(contents, key => own.Exists(held => TextureKey.Pass(held.Digest) == key) || (buffer.Purpose is CommandPurpose.Rehearsal && !graph.Apart.Contains(key.Digest)) ? None : buffer.Resources.Found(key))
           let operation = JsonNamingPolicy.SnakeCaseLower.ConvertName(name)
           from scope in IO.lift(() => {
               buffer.Label = buffer.Purpose is CommandPurpose.Lent ? buffer.Label : operation;
               CommandScope opened = new(this, buffer, order, graph, operation, nodes.Count, StartSpan(operation), progress) { Coding = own };
               buffer.OnDrop(opened.Drop);
               return opened;
           })
           from result in scope.Encoded(nodes, root).Bind(_ => made(scope)).Bracket().MapFail(scope.Abandon)
           from released in IO.lift(scope.Drained)
           from _ in IO.lift(() => scope.Finished(drawn(result)).MapFail(scope.Abandon))
           select result;

    // --- [STREAMS]

    private IO<Unit> Decoded(CommandStream buffer, Picture.Generated picture, StreamFrame frame, UInt128 digest, Option<FramePixels> supplied) {
        return IO.lift(() => buffer.Resources.Found(TextureKey.Pass(digest))).Bind(found => found.IsSome ? unitIO
            : from own in IO.lift(Fault.Unless(buffer.Purpose is not CommandPurpose.Lent, MetalReason.Unsupported, frame.GetType()))
              from streams in IO.lift(() => _shared.Opened(typeof(StreamCache), static _ => Fin.Succ(new StreamCache())))
              let counting = Streams.Counting(picture.Extent)
              from drawn in IO.lift(() => streams.Taken(frame.Number, Named, number => Numbered(number).Bind(counting).Map(static plan => (plan.Earlier, plan.Carried)).IfFail(static _ => (0u, 0UL))))
                  .Transferring(resting => toSeq(Range(resting.Number + 1, frame.Number - resting.Number)).IterM(number => Shown(number, resting.Stream))
                          .Map(_ => streams.Rested(Named(frame.Number).IfNone(digest), frame.Number, resting.Stream)),
                      static resting => IO.lift(resting.Stream.Dispose))
              from kept in IO.lift(() => buffer.Resources.Found(TextureKey.Pass(digest)).ToFin(Fault.Of(MetalReason.OutOfMemory, frame.GetType())))
              select unit);

        IO<Unit> Shown(int number, GraphicsStream stream)
            => from shown in IO.lift(() => Numbered(number).Map(Drawn))
               from ended in Finished(buffer.Pace, commands => Encoded(commands, None, shown, None, supplied, [], frame.GetType().Name, static _ => unitIO, static _ => None, Some(stream)))
               select ended;

        Option<UInt128> Named(int number)
            => frame.Earlier(number).Map(held => new Picture.Generated(picture.Extent, held)).Bind(held => Graph(held, [], supplied).Bind(graph => graph.Digest(held))).ToOption();

        Fin<StreamFrame> Numbered(int number) => number == frame.Number ? frame : frame.Earlier(number);

        Picture.Generated Drawn(StreamFrame at) => ReferenceEquals(at, frame) ? picture : new Picture.Generated(picture.Extent, at);
    }

    private Fin<PictureGraph> Graph(GraphItem root, Seq<KernelResource> readings, Option<FramePixels> supplied)
        => Optional(_graphs.TryGetValue(root.Identity, out KeptGraph? kept) ? kept : null)
            .Filter(held => supplied.IsNone && held.Readings == readings && held.Graph.Current(Contents)).Match<Fin<PictureGraph>>(
                Some: static held => held.Graph,
                None: () => PictureGraph.Lowered(root, readings, Contents, _shared.Pipelines.Stitchable, Support, supplied).Map(graph => {
                    ignore(supplied.IsNone ? fun(() => _graphs.AddOrUpdate(root.Identity, new KeptGraph(readings, graph)))() : unit);
                    return graph;
                }));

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

    internal static Fin<UInt128> Contents(ImageSource source)
        => source switch {
            ImageSource.Frame held => TexturePool.Bounded(held.Data.Extent).Map(_ => held.Data.Digest),
            ImageSource.Held held => held.Resource.Identity,
            ImageSource.Deferred deferred => deferred.Key,
        };

    [Description("A caller's texture as a lease that states what it holds now, so pictures made from it are kept for reuse. What writes it must have ended")]
    public IO<TextureLease> Identified(IMTLTexture texture) => Digest(texture).Bind(digest => IO.lift(() => TextureLease.Lent(texture, Some(digest))));

    private unsafe IO<UInt128> Digest(IMTLTexture texture)
        => (from readable in IO.lift(() => Fault.Unless(texture.Supports(Device, MTLTextureUsage.ShaderRead), ImagingReason.Unsupported,
                (texture.Label, texture.TextureType, texture.StorageMode, texture.Usage)))
            from pipeline in use(_shared.Pipelines.Kernel(new KernelRecord(ShaderFunction.ImagingDigest)))
            from sum in use(IO.lift(() => Textures.Leased<UInt128>([UInt128.Zero])))
            from hashed in Finished(WorkPace.Frame, stream => CommandStream.Encoded(() => {
                ignore(stream.Settled().Spent(new WorkKey(nameof(ShaderFunction.ImagingDigest)), (double)texture.Width * texture.Height));
                return stream.RootCommandBuffer.ComputeCommandEncoder;
            }, pass => {
                pass.SetComputePipelineState(pipeline.Value.State);
                pass.SetTexture(texture, 0);
                pass.SetBuffer(sum.UsedBy(new GpuCommands(stream)), 0, 0);
                UInt128 origin = UInt128.Zero;
                pass.SetBytes((nint)(&origin), (nuint)sizeof(UInt128), ShadingTypes.grid_origin_slot);
                pass.DispatchThreads(texture.DispatchSize, KernelRecord.Group(pipeline.Value.State, texture.DispatchSize));
            }, texture.Label ?? nameof(Identified)))
            from digest in IO.lift(() => *(UInt128*)sum.Buffer.Contents)
            select digest).Bracket();

    // --- [READ_BACKS]

    public IO<PixelFrame> Rendered(Picture picture, FramePixels frame)
        => Rendered(picture, Some(frame)).Bind(read => IO.lift(Fault.Unless(read.Extent == frame.Extent, MetalReason.Mismatch, (read.Extent, frame.Extent)).Map(_ => read)));

    [Description("Renders a picture at the size it has on its own")]
    public IO<PixelFrame> Rendered(Picture picture) => Rendered(picture, None);

    private IO<PixelFrame> Rendered(Picture picture, Option<FramePixels> supplied)
        => Read(stream => Encoded(stream, None, picture, None, supplied, []).Bind(root => stream.Copied(root)),
            (_, copy) => picture.Content is PixelContent.Values { Whole: true }
                ? CommandStream.Numbered(copy.Shared, copy.Extent, picture.Content)
                : CommandStream.Framed(copy.Shared, copy.Extent, picture.Content));

    public IO<T> Measured<T>(Reading<T> reading)
        => reading.Reads.Head.Match(
            Some: root => Read(
                stream => Encoded(stream, None, root, None, None, reading.Reads, nameof(Measured), scope => reading.Reads.IterM(scope.Read), static _ => None),
                (stream, _) => stream.Measured(reading)),
            None: () => IO.lift(reading.From(static asked => Fault.Of(MetalReason.Missing, asked.GetType()))));

    private IO<T> Read<T, TState>(Func<CommandStream, IO<TState>> encode, Func<CommandStream, TState, Fin<T>> collect)
        => Paced(Pace, (from stream in Streamed(Pace)
                        from pending in encode(stream)
                        from submission in Submission.Of(stream)
                        from done in submission.Completed
                        from value in IO.lift(() => collect(stream, pending))
                        select value).Bracket());

    [Description("A lease the CPU can read in place. A texture private to the GPU is copied once all it was submitted for has ended")]
    public IO<TextureLease> Mapped(TextureLease source)
        => source.Texture is { Buffer.StorageMode: MTLStorageMode.Shared }
            ? IO.lift(() => source.Retain().ToFin(Fault.Of(MetalReason.Missing, source.Shape)))
            : IO.lift(() => Textures.Mapped(source.Shape with { Usage = MTLTextureUsage.ShaderRead })).Transferring(
                target => Finished(WorkPace.Frame, stream => stream.Blit(blit => blit.CopyFromTexture(source.UsedBy(new GpuCommands(stream)), 0, 0, default,
                    new MTLSize(source.Shape.Extent.Width, source.Shape.Extent.Height, 1), target.UsedBy(new GpuCommands(stream)), 0, 0, default))).Map(_ => target),
                static target => IO.lift(target.Dispose));
}
