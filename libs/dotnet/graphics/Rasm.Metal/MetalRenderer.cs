using System.Collections.Concurrent;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Drawing;
using System.Runtime.CompilerServices;
using System.Text.Json;
using BitFaster.Caching;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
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
    public required PixelExtent Largest { get; init; }
    public bool Denoising { get; internal init; }
    public required Option<(float Least, float Most)> SpatialScaling { get; init; }
    public required Option<(float Least, float Most)> TemporalScaling { get; init; }
    public required Option<(float Least, float Most)> DenoisedScaling { get; init; }
    public required bool FrameInterpolation { get; init; }

    public static Fin<GpuSupport> Of(IMTLDevice device)
        => from runs in Fault.Unless(device.SupportsFamily(MTLGpuFamily.Metal4), MetalReason.Unsupported, device.Name)
           let side = TexturePool.Limit(device)
           from largest in PixelExtent.Validated(side, side)
           let read = Read(device)
           select new GpuSupport {
               Largest = largest, SpatialScaling = Within(read.enlargement), TemporalScaling = Within(read.temporal_enlargement), DenoisedScaling = Within(read.denoised_enlargement),
               FrameInterpolation = read.interpolation.metal3 is not 0u,
           };

    private static unsafe reconstruction_support Read(IMTLDevice device) {
        reconstruction_support support = NativeMethods.reconstruction_support_read((void*)(nint)device.Handle);
        GC.KeepAlive(device);
        return support;
    }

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
            Picture.Frame or Picture.Retained or Picture.Transformed or Picture.Positional or Picture.Filtered or Picture.Warped or Picture.Convolved or Picture.Masked or Picture.Measured or Picture.Quantized or Picture.Sorted or Picture.Guide or Picture.Image or Picture.Generated or Picture.Pattern or Picture.Composited or Picture.Kernel => unit,
        };
}

public sealed class MetalRenderer : IRenderer, IDisposable {
    private sealed class SharedDevice : IDisposable {
        private readonly ConcurrentDictionary<(Type Kind, object Key), Lazy<Fin<IDisposable>>> _opened = new();
        private readonly HeldResource<IMTL4CommandQueue> _nativeQueue;

        internal IMTLCommandQueue Queue { get; }
        internal PacedQueue Paced { get; } = new();
        internal PipelineCache Pipelines { get; }
        internal TexturePool Textures { get; }

        internal SharedDevice(IMTLDevice device) {
            Queue = Optional(device.CreateCommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)).ThrowIfFail();
            Pipelines = new PipelineCache(device);
            Textures = new TexturePool(device);
            _nativeQueue = new HeldResource<IMTL4CommandQueue>(() => Optional(device.CreateMTL4CommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)));
        }

        internal Fin<T> Opened<T>(object key, Func<IMTL4CommandQueue, Fin<T>> open) where T : class, IDisposable {
            (Type Kind, object Key) id = (typeof(T), key);
            Lazy<Fin<IDisposable>> entry = _opened.GetOrAdd(id, static (_, state) =>
                new(() => Try.lift(() => state.Queue.Value.Bind(state.Open)).Run().Map<IDisposable>(static held => held)), (Queue: _nativeQueue, Open: open));
            return entry.Value.Map(static held => (T)held).MapFail(error => ignore(_opened.TryRemove(new(id, entry))).Return(error));
        }

        public void Dispose() {
            using NSAutoreleasePool pool = new();
            ignore(CommandResources.Released(toSeq(_opened.Values).Choose(static entry => entry.IsValueCreated ? entry.Value.ToOption() : None)
                + Seq<IDisposable>(_nativeQueue, Pipelines, Textures, Queue)));
        }
    }

    public const string InstrumentationName = "Rasm.Metal";

    private static readonly string? s_instrumentationVersion = typeof(MetalRenderer).Assembly.GetName().Version?.ToString();
    private static readonly ActivitySource s_activities = new(InstrumentationName, s_instrumentationVersion);
    private static readonly Meter s_metrics = new(InstrumentationName, s_instrumentationVersion);
    private static readonly Histogram<double> s_gpuDuration = s_metrics.CreateHistogram<double>("metal.gpu.duration", "s");
    private static readonly Histogram<double> s_scheduleDuration = s_metrics.CreateHistogram<double>("metal.schedule.duration", "s");
    private static readonly Counter<long> s_gpuFailures = s_metrics.CreateCounter<long>("metal.gpu.failures");

    private static readonly SingletonCache<NativeHandle, SharedDevice> s_devices = new();
    private static readonly Lock s_opening = new();

    private readonly SharedDevice _shared;
    private readonly Option<Func<IMTLDevice, Fin<IDenoiser>>> _denoising;
    private readonly HeldResource<IDenoiser> _denoiser;
    private readonly Scoped<CommandResources> _owned;
    private readonly ConditionalWeakTable<object, PictureGraph> _graphs = [];

    public IMTLDevice Device { get; }
    public GpuSupport Support { get; }
    public WorkPace Pace { get; }
    public PipelineFiles Pipelines { get; }

    private MetalRenderer(
        IMTLDevice device, Lifetime<SharedDevice> shared, GpuSupport support, WorkPace pace, PipelineFiles pipelines, Option<Func<IMTLDevice, Fin<IDenoiser>>> denoising) {
        (Device, Pace, Pipelines, Support, _shared, _denoising) = (device, pace, pipelines, support with { Denoising = denoising.IsSome }, shared.Value, denoising);
        _denoiser = new HeldResource<IDenoiser>(() => denoising.ToFin(Fault.Of(MetalReason.NoDenoiser, nameof(Denoise))).Bind(open => open(device)));
        _owned = new Scoped<CommandResources>(new CommandResources(shared, _denoiser));
    }

    public IMTLCommandQueue Queue => _shared.Queue;
    public TexturePool Textures => _shared.Textures;
    public FramePresenter Presenter => new(_shared.Pipelines, _shared.Textures);
    public PixelExtent Largest => Support.Largest;
    internal Fin<IDenoiser> Denoiser => _denoiser.Value;

    // --- [CAPABILITIES]

    public unsafe Fin<PixelExtent> RenderExtent(PixelExtent output, float enlargement) {
        reconstruction_size size = NativeMethods.reconstruction_render_size((void*)(nint)Device.Handle, new() { width = (uint)output.Width, height = (uint)output.Height }, enlargement);
        GC.KeepAlive(Device);
        return PixelExtent.Validated((int)size.width, (int)size.height);
    }

    public Fin<EffectReach> Reach(GuidePrefilter prefilter) => Denoiser.Bind(held => held.Reach(prefilter));
    public Fin<EffectReach> Reach(PictureStep step, PixelExtent whole) => PictureOperations.Reach(step, whole);

    // --- [OWNERSHIP]

    public static IO<MetalRenderer> Default
        => IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault)))).Bind(For);

    public static IO<MetalRenderer> For(IMTLDevice device)
        => On(device, WorkPace.Shared, new PipelineFiles { Folder = Path.Join(PipelineArchive.Folder().FullName, nameof(GraphicsSession)) }, None);

    public IO<MetalRenderer> With(Func<IMTLDevice, Fin<IDenoiser>>? denoiser = null, WorkPace? pace = null, PipelineFiles? pipelines = null)
        => IO.lift(Held).Using(_ => On(Device, pace ?? Pace, pipelines ?? Pipelines, Optional(denoiser) || _denoising), static held => IO.lift(held.Dispose));

    private static IO<MetalRenderer> On(IMTLDevice device, WorkPace pace, PipelineFiles pipelines, Option<Func<IMTLDevice, Fin<IDenoiser>>> denoising)
        => IO.lift(() => GpuSupport.Of(device).Map(support => {
            lock (s_opening)
                return new MetalRenderer(device, s_devices.Acquire(device.Handle, _ => new SharedDevice(device)), support, pace, pipelines, denoising);
        }));

    public Fin<T> Opened<TKey, T>(TKey key, Func<IMTL4CommandQueue, Fin<T>> open) where TKey : notnull where T : class, IDisposable
        => Held().Bind(held => {
            using (held)
                return _shared.Opened(key, open);
        });

    private Fin<Lifetime<CommandResources>> Held()
        => _owned.TryCreateLifetime(out Lifetime<CommandResources>? held) ? held : Error.New(new ObjectDisposedException(nameof(MetalRenderer)));

    // --- [FRAMES]

    public Fin<Unit> Accepts(Picture picture) => Graph(picture, [], None).Map(static _ => unit);

    public IO<Submission> Submit(Picture picture, FrameTextures frame, Seq<KernelResource> readings = default, Option<IProgress<double>> progress = default)
        => Submitted(frame, picture, readings.Distinct().Strict(), progress);

    public IO<Submission> Submit(KernelRun run, FrameOrder? order = null) => Submitted(order ?? Paced(), run);
    public IO<Unit> Prepare(Picture picture, FrameTextures frame) => Rehearsed(frame with { Settled = false }, picture);
    public IO<Unit> Prepare(KernelRun run, FrameOrder? order = null) => Rehearsed(order ?? Paced(), run);
    public Fin<Unit> Encode(Picture picture, FrameTextures frame, IMTLCommandBuffer commands) => Lent(frame with { Settled = false }, picture, commands);
    public Fin<Unit> Encode(KernelRun run, IMTLCommandBuffer commands, FrameOrder? order = null) => Lent(order ?? Paced(), run, commands);

    public IO<Submission> Copy(FrameTexture source, FrameTexture destination, Option<Rectangle> region = default,
        Option<(PixelContent Source, PixelContent Destination)> color = default)
        => Submitted(WorkPace.Frame, stream => IO.lift(() =>
            from read in source.Kept(stream.Resources)
            from written in destination.Kept(stream.Resources)
            from transfer in stream.Transfer(this, read.Texture, written.Texture, region, color)
            select transfer).Bind(static transfer => transfer));

    // --- [ORDER]

    private FrameOrder Paced() => new() { Pace = Pace };

    private IO<Submission> Submitted(FrameOrder order, GraphItem root, Seq<KernelResource> readings = default, Option<IProgress<double>> progress = default) {
        return use(() => order, static held => IO.lift(held.Raised)).Bind(held => held.Queue.Match(Some: Queued, None: () => Issued(held))).BracketFail();

        IO<Submission> Issued(FrameOrder frame, Scoped<IMTLSharedEvent>? turn = null)
            => Submitted(frame.Pace, stream => {
                ignore(turn is null ? unit : stream.Resources.Keep(turn.CreateLifetime()));
                return Encoded(stream, root, Some(frame), readings, progress);
            });

        IO<Submission> Queued(IMTL4CommandQueue queue)
            => IO.lift(() => Optional(Device.CreateSharedEvent()).ToFin(Fault.Of(MetalReason.Refused, nameof(order.Queue)))
                    .Map(static turn => (Event: turn, Scope: new Scoped<IMTLSharedEvent>(turn))))
                .Using(turn => IO.lift(() => queue.SignalEvent(turn.Event, 1)).Bind(_ =>
                    Issued(order with { Waits = order.Waits.Add((turn.Event, 1)), Signals = order.Signals.Add((turn.Event, 2)) }, turn.Scope)
                        .Ensuring(result => result.IsSucc ? IO.lift(() => queue.WaitForEvent(turn.Event, 2)) : unitIO)),
                    static turn => IO.lift(turn.Scope.Dispose));
    }

    private IO<Unit> Rehearsed(FrameOrder order, GraphItem root)
        => Away((from stream in Streamed(order.Pace, CommandPurpose.Rehearsal)
                 from encoded in Encoded(stream, root, Some(order.Apart))
                 from written in IO.lift(stream.Written)
                 select unit).Bracket());

    private Fin<Unit> Lent(FrameOrder order, GraphItem root, IMTLCommandBuffer commands) {
        using NSAutoreleasePool pool = new();
        return (from ended in use(() => order, static held => IO.lift(held.Raised))
                from matched in IO.lift(() => Fault.Unless(commands.Device.Handle == Device.Handle, MetalReason.Mismatch, commands.Device.Name))
                from open in IO.lift(() => Fault.Unless(commands.Status is MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued, MetalReason.Refused, commands.Status))
                from retains in IO.lift(() => Fault.Unless(commands.RetainedReferences, MetalReason.Unsupported, nameof(commands.RetainedReferences)))
                from unqueued in IO.lift(() => Fault.Unless(order.Queue.IsNone, MetalReason.Unsupported, nameof(order.Queue)))
                from recorded in (from stream in Streamed(order.Pace, CommandPurpose.Lent, Some(commands))
                                  from encoded in Encoded(stream, root, Some(order))
                                  from handed in IO.liftVAsync(stream.HandedAsync)
                                  select unit).Bracket()
                select unit).BracketFail().RunSafe();
    }

    private IO<Submission> Submitted<T>(WorkPace pace, Func<CommandStream, IO<T>> encode)
        => Paced(pace, (from stream in Streamed(pace)
                        from encoded in encode(stream)
                        from submission in Submission.Of(stream)
                        select submission).BracketFail());

    internal IO<Unit> Finished<T>(WorkPace pace, Func<CommandStream, IO<T>> encode)
        => use(Submitted(pace, encode)).Bind(static submission => submission.Completed).Bracket();

    private static IO<T> Paced<T>(WorkPace pace, IO<T> work) => pace.Share < 1d ? Away(work) : work;
    private static IO<T> Away<T>(IO<T> work) => IO.liftAsync(environment => Task.Run(() => work.RunAsync(environment).AsTask(), environment.Token));

    private IO<CommandStream> Streamed(WorkPace pace, CommandPurpose purpose = CommandPurpose.Own, Option<IMTLCommandBuffer> lent = default)
        => use(IO.lift(environment => Started(pace, purpose, lent, environment.Token)));

    private Fin<CommandStream> Started(WorkPace pace, CommandPurpose purpose, Option<IMTLCommandBuffer> lent, CancellationToken cancellation)
        => Held().Bind(held => Try.lift(() => {
            using NSAutoreleasePool pool = new();
            return lent.Map(Fin.Succ).IfNone(() => CommandStream.Opened(Queue)).Map(first => {
                using IDisposable? opened = lent.IsSome ? null : first;
                return new CommandStream(first, Textures, held.Dispose, _shared.Pipelines, _shared.Paced, pace, purpose, cancellation);
            });
        }).Run().MapFail(error => fun(held.Dispose)().Return(error)));

    private IO<Option<IMTLTexture>> Encoded(
        CommandStream buffer, GraphItem root, Option<FrameOrder> requested = default, Seq<KernelResource> readings = default, Option<IProgress<double>> progress = default,
        Option<FramePixels> supplied = default, Option<GraphicsStream> coding = default, string? name = null)
        => from graph in IO.lift(() => Graph(root, readings, supplied))
           from frame in IO.lift(() => requested.Bind(static held => held.Textures).Traverse(textures => textures.Kept(buffer.Resources)).As())
           let order = frame.Map<FrameOrder>(static held => held) || requested
           from own in IO.lift(coding.Traverse(stream => graph.Digest(root).Map(digest => (Digest: digest, Stream: stream))).As())
           from played in graph.Replays.Filter(row => !own.Exists(held => held.Digest == row.Digest)).IterM(row => Decoded(buffer, row.Picture, row.Frame, row.Digest, supplied))
           let bound = frame.ToSeq().Bind(textures => graph.Identified().Choose(entry => textures.Bound(entry.Supplied)
               .Map(plane => (entry.Digest, Plane: plane, Read: textures.Settled && entry.Required && plane.Digest.IsNone)))).Strict()
           from hashed in toSeq(bound.Filter(static entry => entry.Read).Map(static entry => entry.Plane).DistinctBy(static plane => plane.Texture.Handle))
               .MapM(plane => Digest(plane).Map(digest => (plane.Texture.Handle, digest)))
           let digests = toHashMap(hashed)
           let contents = toHashMap(bound.Choose(entry => (entry.Plane.Digest || digests.Find(entry.Plane.Texture.Handle)).Map(digest => (entry.Digest, digest))))
           from observed in IO.lift(() => buffer.Cache.Observe(contents))
           let nodes = graph.Compiled(contents, key => own.Exists(held => TextureKey.Pass(held.Digest) == key) || (buffer.Purpose is CommandPurpose.Rehearsal && !graph.Apart.Contains(key.Digest)) ? None : buffer.Cache.Found(key))
           let operation = JsonNamingPolicy.SnakeCaseLower.ConvertName(name ?? (root is KernelRun ? nameof(KernelRun) : nameof(Picture.Frame)))
           from scope in IO.lift(() => {
               if (buffer.Purpose is not CommandPurpose.Lent)
                   buffer.Label = operation;
               CommandScope opened = new(this, buffer, order, graph, operation, nodes.Count, StartSpan(operation), progress) { Coding = own };
               buffer.OnDrop(opened.Drop);
               ignore(order.Iter(held => buffer.After(held.Waits)));
               return opened;
           })
           from drawn in (from encoded in scope.Encoded(nodes, root)
                          from texture in root is Picture picture ? scope.Texture(picture).Map(Some) : IO.pure(Option<IMTLTexture>.None)
                          from read in readings.IterM(scope.Read)
                          select texture).Bracket().MapFail(scope.Abandon)
           from released in IO.lift(scope.Drained)
           from _ in IO.lift(() => scope.Finished(drawn).MapFail(scope.Abandon))
           select drawn;

    private IO<Unit> Decoded(CommandStream buffer, Picture.Generated picture, StreamFrame frame, UInt128 digest, Option<FramePixels> supplied) {
        return IO.lift(() => buffer.Cache.Found(TextureKey.Pass(digest))).Bind(found => found.IsSome ? unitIO
            : from own in IO.lift(Fault.Unless(buffer.Purpose is not CommandPurpose.Lent, MetalReason.Unsupported, frame.GetType()))
              from streams in IO.lift(() => _shared.Opened(typeof(StreamCache), static _ => Fin.Succ(new StreamCache())))
              let counting = Streams.Counting(picture.Extent)
              from drawn in IO.lift(() => streams.Taken(frame.Number, Named, number => Numbered(number).Bind(counting).Map(static plan => (plan.Earlier, plan.Carried)).IfFail(static _ => (0u, 0UL))))
                  .Using(resting => toSeq(Range(resting.Number + 1, frame.Number - resting.Number)).IterM(number => Shown(number, resting.Stream))
                          .Map(_ => Named(frame.Number).IfNone(digest)),
                      (resting, result) => IO.lift(() => result.Match(
                          Succ: key => streams.Rested(key, frame.Number, resting.Stream),
                          Fail: _ => fun(resting.Stream.Dispose)())))
              from kept in IO.lift(() => buffer.Cache.Found(TextureKey.Pass(digest)).ToFin(Fault.Of(MetalReason.OutOfMemory, frame.GetType())))
              select unit);

        IO<Unit> Shown(int number, GraphicsStream stream)
            => IO.lift(() => Numbered(number).Map(Drawn)).Bind(shown => Finished(buffer.Pace, commands => Encoded(commands, shown, supplied: supplied, coding: Some(stream), name: frame.GetType().Name)));

        Option<UInt128> Named(int number)
            => frame.Earlier(number).Map(Sized).Bind(held => Graph(held, [], supplied).Bind(graph => graph.Digest(held))).ToOption();

        Fin<StreamFrame> Numbered(int number) => number == frame.Number ? frame : frame.Earlier(number);

        Picture.Generated Drawn(StreamFrame at) => ReferenceEquals(at, frame) ? picture : Sized(at);

        Picture.Generated Sized(StreamFrame at) => new(at.Passing.IfNone(picture.Extent), at);
    }

    private Fin<PictureGraph> Graph(GraphItem root, Seq<KernelResource> readings, Option<FramePixels> supplied)
        => supplied.IsNone && _graphs.TryGetValue(root.Identity, out PictureGraph? kept) && kept.Current(readings) ? kept
            : PictureGraph.Lowered(root, readings, Contents, _shared.Pipelines.Stitchable, Support, supplied).Map(graph => {
                ignore(supplied.IsNone ? fun(() => _graphs.AddOrUpdate(root.Identity, graph))() : unit);
                return graph;
            });

    // --- [TELEMETRY]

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

    internal Fin<UInt128> Contents(PixelSource source)
        => source switch {
            PixelSource.Frame held => Textures.Bounded(held.Data.Extent).Map(_ => held.Data.Digest),
            PixelSource.Held held => held.Resource.Identity,
            PixelSource.Deferred deferred => deferred.Key,
        };

    public IO<TextureLease> Identified(IMTLTexture texture) => Digest(texture).Bind(digest => IO.lift(() => TextureLease.Lent(texture, Some(digest))));

    private unsafe IO<UInt128> Digest(FrameTexture plane)
        => from texture in IO.lift(() => plane.Texture)
           from readable in IO.lift(() => Fault.Unless(texture.Supports(Device, MTLTextureUsage.ShaderRead), ImagingReason.Unsupported,
               (texture.Label, texture.TextureType, texture.StorageMode, texture.Usage)))
           let held = plane is TextureLease lease ? lease : TextureLease.Lent(texture)
           from digest in Measured(PlannedOperation.Of(nameof(Planners.imaging_measurement_plan), static pins => new imaging_measurement { rows = pins.Of<imaging_measured>(new imaging_measured()), row_count = 1 },
               imaging_measurement_role.digest, [(imaging_measurement_role.picture, new KernelVolume.Held(held))]).Run(held.Shape.Extent, version: None, KernelOutput.Rows.Of<UInt128>(1)).Rows().Read<UInt128>(), WorkPace.Frame)
           select digest.Span[0];

    // --- [READ_BACKS]

    public IO<PixelFrame> Rendered(Picture picture, FramePixels frame)
        => Rendered(picture, Some(frame)).Bind(read => IO.lift(Fault.Unless(read.Extent == frame.Extent, MetalReason.Mismatch, (read.Extent, frame.Extent)).Map(_ => read)));

    public IO<PixelFrame> Rendered(Picture picture) => Rendered(picture, None);

    private IO<PixelFrame> Rendered(Picture picture, Option<FramePixels> supplied)
        => Read(Pace, stream => Encoded(stream, picture, supplied: supplied, name: nameof(Rendered)).Bind(drawn => IO.lift(drawn.ToFin(Fault.Of(MetalReason.Missing, picture.GetType())))).Bind(stream.Copied),
            (_, copy) => picture.Content is PixelContent.Values { Whole: true }
                ? CommandStream.Numbered(copy.Shared, copy.Extent, picture.Content)
                : CommandStream.Framed(copy.Shared, copy.Extent, picture.Content));

    public IO<T> Measured<T>(Reading<T> reading) => Measured(reading, Pace);
    public IO<T> Measured<T>(Reading<T> reading, TemporalHistory history, bool cut = false) => Measured(reading, Pace, Some(new FrameOrder { Pace = Pace, History = Some(history), Reset = cut }));

    private IO<T> Measured<T>(Reading<T> reading, WorkPace pace, Option<FrameOrder> order = default)
        => reading.Reads.Head.Match(
            Some: root => Read(pace, stream => Encoded(stream, root, order, reading.Reads, name: nameof(Measured)), (stream, _) => stream.Measured(reading)),
            None: () => IO.lift(reading.From(static asked => Fault.Of(MetalReason.Missing, asked.GetType()))));

    private IO<T> Read<T, TState>(WorkPace pace, Func<CommandStream, IO<TState>> encode, Func<CommandStream, TState, Fin<T>> collect)
        => Paced(pace, (from stream in Streamed(pace)
                        from pending in encode(stream)
                        from submission in Submission.Of(stream)
                        from done in submission.Completed
                        from value in IO.lift(() => collect(stream, pending))
                        select value).Bracket());

    public IO<TextureLease> Mapped(TextureLease source)
        => source.Texture is { Buffer.StorageMode: MTLStorageMode.Shared }
            ? IO.lift(() => source.Retain().ToFin(Fault.Of(MetalReason.Missing, source.Shape)))
            : IO.lift(() => Textures.Mapped(source.Shape with { Usage = MTLTextureUsage.ShaderRead })).Transferring(
                target => Finished(WorkPace.Frame, stream => stream.Blit(blit => blit.CopyFromTexture(source.UsedBy(new GpuCommands(stream)), 0, 0, default,
                    new MTLSize(source.Shape.Extent.Width, source.Shape.Extent.Height, 1), target.UsedBy(new GpuCommands(stream)), 0, 0, default))).Map(_ => target),
                static target => IO.lift(target.Dispose));

    // --- [CLEANUP]

    public void Dispose() => _owned.Dispose();
}
