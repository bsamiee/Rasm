using System.Collections.Concurrent;
using System.ComponentModel;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json;
using BitFaster.Caching;
using CoreImage;
using Foundation;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Shading;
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

public sealed class MetalRenderer : IRenderer, IDisposable {
    private sealed class SharedDevice : IDisposable {
        private readonly ConcurrentDictionary<(Type Kind, object Key), IDisposable> _opened = new();
        private readonly HeldResource<IMTL4CommandQueue> _nativeQueue;

        internal IMTLCommandQueue Queue { get; }
        internal PacedQueue Paced { get; } = new();
        internal PipelineCache Pipelines { get; }
        internal TexturePool Textures { get; }
        internal MpsKernelCache MpsKernels { get; }
        internal GraphCache Graphs { get; }
        internal HeldResource<CIContext> Context { get; }

        internal SharedDevice(IMTLDevice device) {
            Queue = Optional(device.CreateCommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)).ThrowIfFail();
            Pipelines = new PipelineCache(device);
            Textures = new TexturePool(device);
            MpsKernels = new MpsKernelCache(device);
            Graphs = new GraphCache(device);
            Context = new HeldResource<CIContext>(() => CoreImageRendering.Context(Queue));
            _nativeQueue = new HeldResource<IMTL4CommandQueue>(() => Optional(device.CreateMTL4CommandQueue()).ToFin(Fault.Of(MetalReason.Refused, device.Name)));
        }

        internal Fin<T> Opened<T>(object key, Func<IMTL4CommandQueue, Fin<T>> open) where T : class, IDisposable
            => ((HeldResource<T>)_opened.GetOrAdd((typeof(T), key), static (_, make) => new HeldResource<T>(make), () => _nativeQueue.Value.Bind(open))).Value;

        public void Dispose() {
            using NSAutoreleasePool pool = new();
            _ = (toSeq(_opened.Values) + Seq<IDisposable>(_nativeQueue, Graphs, MpsKernels, Pipelines, Textures, Context, Queue))
                .Map(static owned => Try.lift(owned.Dispose).Run()).Strict().Traverse(identity).As().ThrowIfFail();
        }
    }

    private sealed class Owned(Lifetime<SharedDevice> shared, HeldResource<IDenoiser> denoiser) : IDisposable {
        public void Dispose()
            => _ = (Try.lift(denoiser.Dispose).Run(), Try.lift(shared.Dispose).Run()).Apply(static (_, _) => unit).As().ThrowIfFail();
    }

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
    public GpuPace Pace { get; }

    internal MpsKernelCache MpsKernels => _shared.MpsKernels;
    internal GraphCache Graphs => _shared.Graphs;
    internal HeldResource<CIContext> Context => _shared.Context;
    internal Fin<IDenoiser> Denoiser => _denoiser.Value;

    [Description("How far the denoiser reads around a pixel, for cleaning a picture in windows that share one input scale")]
    public Fin<EffectReach> DenoiserReach(GuidePrefilter prefilter) => Denoiser.Bind(held => held.Reach(prefilter));

    private MetalRenderer(IMTLDevice device, Lifetime<SharedDevice> shared, GpuSupport support, GpuPace pace, Option<Func<IMTLDevice, Fin<IDenoiser>>> denoising) {
        (Device, Pace, Support, _shared, _denoising) = (device, pace, support with { Denoising = denoising.IsSome }, shared.Value, denoising);
        _denoiser = new HeldResource<IDenoiser>(() => denoising.ToFin(Fault.Of(MetalReason.NoDenoiser, nameof(Denoise))).Bind(open => open(device)));
        _owned = new Scoped<Owned>(new Owned(shared, _denoiser));
    }

    // --- [OWNERSHIP]

    [Description("A renderer of the caller's own on the default GPU")]
    public static IO<MetalRenderer> Default
        => IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault)))).Bind(For);

    [Description("A renderer of the caller's own on this GPU. Renderers on one GPU share its queue, pipelines and textures, which close with the last of them, so hold one for as long as you draw")]
    public static IO<MetalRenderer> For(IMTLDevice device) => On(device, GpuPace.Shared, None);

    [Description("Another renderer on the same GPU, with a denoiser of its own that opens at its first use, or with another pace. What is left out is as here")]
    public IO<MetalRenderer> With(Func<IMTLDevice, Fin<IDenoiser>>? denoiser = null, GpuPace? pace = null)
        => IO.lift(Held).Using(_ => On(Device, pace ?? Pace, Optional(denoiser) || _denoising), static held => IO.lift(held.Dispose));

    private static IO<MetalRenderer> On(IMTLDevice device, GpuPace pace, Option<Func<IMTLDevice, Fin<IDenoiser>>> denoising)
        => IO.lift(() => GpuSupport.Of(device).Map(support => {
            lock (s_opening)
                return new MetalRenderer(device, s_devices.Acquire(device.RegistryId, _ => new SharedDevice(device)), support, pace, denoising);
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
    public Fin<Unit> Accepts(Picture picture) => PictureGraph.Lowered(picture, [], Contents, _shared.Pipelines.Stitchable, Support).Map(static _ => unit);

    [Description("Draws a picture into a caller's textures and returns once the work is committed. Refused, failed or cancelled before that, the target keeps what it held")]
    public IO<Submission> Submit(Picture picture, FrameTextures frame, Seq<Picture.Measured> readings = default, Option<IProgress<double>> progress = default)
        => (from ended in use(() => frame, static textures => IO.lift(textures.Raised))
            from submission in Submitted(frame.Pace, stream => Encoded(stream, Some(frame), picture, progress, None, readings.Distinct().Strict()).Map(static _ => unit))
            select submission).BracketFail();

    [Description("Runs a kernel for what it writes into textures and buffers its caller holds")]
    public IO<Submission> Submit(KernelRun run, GpuPace? pace = null)
        => Submitted(pace ?? Pace, stream => Encoded(stream, None, run, None, None, [], nameof(KernelRun), static _ => IO.pure(unit), static _ => None));

    [Description("Compiles and measures what a picture needs in a host's commands, and writes nothing. A live view calls it when its picture changes. What a host's commands cannot take is refused here first")]
    public IO<Unit> Prepare(Picture picture, FrameTextures frame)
        => (from stream in Streamed(frame.Pace, CommandPurpose.Rehearsal)
            from encoded in Encoded(stream, Some(frame with { History = None, Waits = [], Signals = [], Settled = false }), picture, None, None, [])
            from written in IO.lift(stream.Written)
            select unit).Bracket();

    [Description("Records a picture into the command buffer of a host, after what it holds, and commits nothing. What the picture reads is held until the buffer ends. A step that needs a command of its own, or was never prepared, is refused by name, so the host never waits. Do not commit the buffer after a failure, as it can hold a part of the picture. A Metal 4 host submits instead, and orders the frame by its shared events")]
    public Fin<Unit> Encode(Picture picture, FrameTextures frame, IMTLCommandBuffer commands)
        => (from ended in use(() => frame, static textures => IO.lift(textures.Raised))
            from matched in IO.lift(() => Fault.Unless(commands.Device.RegistryId == Device.RegistryId, MetalReason.Mismatch, commands.Device.Name))
            from stream in Streamed(frame.Pace, CommandPurpose.Lent, Some(commands))
            from encoded in Encoded(stream, Some(frame with { Settled = false }), picture, None, None, [])
            from handed in IO.lift(stream.Handed)
            from kept in IO.lift(() => new GpuCommands(commands).Keep(stream))
            select unit).BracketFail().RunSafe();

    [Description("Copies a texture into another on this GPU, converted to that one's format and color")]
    public IO<Submission> Copy(FrameTexture source, FrameTexture destination, Option<Rectangle> region = default,
        Option<(ColorMetadata Source, ColorMetadata Destination)> color = default)
        => Submitted(GpuPace.Frame, stream => IO.lift(() =>
            from read in source.Kept(stream.Resources)
            from written in destination.Kept(stream.Resources)
            from transfer in stream.Transfer(source.Texture, destination.Texture, region, color)
            select transfer).Bind(static transfer => transfer));

    private IO<Submission> Submitted(GpuPace pace, Func<CommandStream, IO<Unit>> encode)
        => Paced(pace, (from stream in Streamed(pace)
                        from encoded in encode(stream)
                        from submission in Submission.Of(stream)
                        select submission).BracketFail());

    private IO<Unit> Finished(GpuPace pace, Func<CommandStream, IO<Unit>> encode)
        => (from submission in use(Submitted(pace, encode))
            from done in submission.Completed
            select done).Bracket();

    private static IO<T> Paced<T>(GpuPace pace, IO<T> work)
        => pace.Rests ? IO.liftAsync(environment => Task.Run(() => work.RunAsync(environment).AsTask(), environment.Token)) : work;

    private IO<CommandStream> Streamed(GpuPace pace, CommandPurpose purpose = CommandPurpose.Own, Option<IMTLCommandBuffer> lent = default)
        => use(IO.lift(environment => Started(pace, purpose, lent, environment.Token)));

    private Fin<CommandStream> Started(GpuPace pace, CommandPurpose purpose, Option<IMTLCommandBuffer> lent, CancellationToken cancellation)
        => Held().Bind(held => Try.lift(() => {
            using NSAutoreleasePool pool = new();
            return lent.Map(Fin.Succ).IfNone(() => CommandStream.Opened(Queue)).Map(first => {
                using IDisposable? opened = lent.IsSome ? null : first;
                return new CommandStream(first, new CommandResources(Textures, held.Dispose), _shared.Pipelines, _shared.Paced, pace, purpose, cancellation);
            });
        }).Run().MapFail(error => fun(held.Dispose)().Return(error)));

    private IO<IMTLTexture> Encoded(
        CommandStream buffer, Option<FrameTextures> frame, Picture pass, Option<IProgress<double>> progress, Option<FramePixels> supplied, Seq<Picture.Measured> readings)
        => Encoded(buffer, frame, pass, progress, supplied, readings, frame.IsSome ? nameof(Picture.Frame) : nameof(Rendered), scope =>
            from image in scope.Image(pass)
            from read in readings.MapM(reading => scope.Image(reading).Bind(image => buffer.Reading(reading, image)))
            select image.Texture, static texture => Some(texture));

    private IO<T> Encoded<T>(
        CommandStream buffer, Option<FrameTextures> frame, GraphItem root, Option<IProgress<double>> progress, Option<FramePixels> supplied, Seq<Picture.Measured> readings,
        string name, Func<CommandScope, IO<T>> made, Func<T, Option<IMTLTexture>> drawn)
        => from graph in IO.lift(() => PictureGraph.Lowered(root, readings, Contents, _shared.Pipelines.Stitchable, Support, supplied))
           let bound = frame.ToSeq().Bind(textures => graph.Identified().Choose(entry =>
               Optional(entry.Node.Work as Work.Supplied).Bind(textures.Bound)
                   .Map(plane => (entry.Node.Digest, Plane: plane, Read: textures.Settled && entry.Required && plane.Digest.IsNone)))).Strict()
           from hashed in toSeq(bound.Filter(static entry => entry.Read).Map(static entry => entry.Plane.Texture).DistinctBy(static texture => texture.Handle))
               .MapM(texture => Digest(texture).Map(digest => (texture.Handle, digest)))
           let digests = toHashMap(hashed)
           let contents = toHashMap(bound.Choose(entry => (entry.Plane.Digest || digests.Find(entry.Plane.Texture.Handle)).Map(digest => (entry.Digest, digest))))
           from observed in IO.lift(() => buffer.Resources.Observe(contents))
           let nodes = graph.Compiled(contents, buffer.Resources.Found)
           let operation = JsonNamingPolicy.SnakeCaseLower.ConvertName(name)
           from scope in IO.lift(() => {
               buffer.Label = buffer.Purpose is CommandPurpose.Lent ? buffer.Label : operation;
               CommandScope opened = new(this, buffer, frame, graph, operation, nodes.Count, StartSpan(operation), progress);
               buffer.OnDrop(opened.Drop);
               return opened;
           })
           from result in scope.Encoded(nodes, root).Bind(_ => made(scope)).Bracket().MapFail(scope.Abandon)
           from released in IO.lift(scope.Drained)
           from _ in IO.lift(() => scope.Finished(drawn(result)).MapFail(scope.Abandon))
           select result;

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
            ImageSource.File file => TextureCache.Digest(file, new FileInfo(file.Path)),
            ImageSource.Held held => held.Resource.Identity,
            ImageSource.Deferred deferred => deferred.Key,
        };

    [Description("A caller's texture as a lease that states what it holds now, so pictures made from it are kept for reuse. What writes it must have ended")]
    public IO<TextureLease> Identified(IMTLTexture texture) => Digest(texture).Bind(digest => IO.lift(() => TextureLease.Lent(texture, Some(digest))));

    private unsafe IO<UInt128> Digest(IMTLTexture texture)
        => (from readable in IO.lift(() => Fault.Unless(texture.Supports(Device, MTLTextureUsage.ShaderRead), ImagingReason.Unsupported,
                (texture.Label, texture.TextureType, texture.StorageMode, texture.Usage)))
            from pipeline in use(_shared.Pipelines.Kernel(new KernelRecord(ShaderFunction.TextureDigest)))
            from sum in use(IO.lift(() => Textures.Leased<UInt128>([UInt128.Zero])))
            from hashed in Finished(GpuPace.Frame, stream => CommandStream.Encoded(() => {
                ignore(stream.Settled().Spent(new WorkKey(nameof(ShaderFunction.TextureDigest)), (double)texture.Width * texture.Height));
                return stream.RootCommandBuffer.ComputeCommandEncoder;
            }, pass => {
                pass.SetComputePipelineState(pipeline.Value.State);
                pass.SetTexture(texture, 0);
                pass.SetBuffer(sum.UsedBy(new GpuCommands(stream)), 0, 0);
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
        => Read(picture, supplied, [], static (stream, root) => stream.Copied(root),
            (_, copy) => IO.lift(() => CommandStream.Framed(copy.Shared, copy.Extent, picture.Content)));

    public IO<T> Measured<T>(Reading<T> reading)
        => reading.Measured.Head.Match(
            Some: root => Read(root, None, reading.Measured, static (_, _) => IO.pure(unit), (buffer, _) => IO.lift(() => buffer.Measured(reading))),
            None: () => IO.lift(reading.From(static _ => None)));

    private IO<T> Read<T, TState>(Picture pass, Option<FramePixels> supplied, Seq<Picture.Measured> readings,
        Func<CommandStream, IMTLTexture, IO<TState>> prepare, Func<CommandStream, TState, IO<T>> collect)
        => Paced(Pace, (from stream in Streamed(Pace)
                        from root in Encoded(stream, None, pass, None, supplied, readings)
                        from pending in prepare(stream, root)
                        from submission in Submission.Of(stream)
                        from done in submission.Completed
                        from value in collect(stream, pending)
                        select value).Bracket());

    [Description("Rows of a buffer a kernel wrote or its caller holds, copied for the CPU once the work before them has ended")]
    public unsafe IO<ReadOnlyMemory<T>> Read<T>(KernelRows rows) where T : unmanaged {
        nuint length = (nuint)rows.Count * (nuint)rows.Stride;
        return (from alike in IO.lift(() => Fault.Unless(rows.Stride == Unsafe.SizeOf<T>(), MetalReason.Mismatch, (typeof(T), rows.Stride)))
                from read in use(IO.lift(() => Textures.Leased(nuint.Max(1, length), MTLResourceOptions.StorageModeShared | MTLResourceOptions.HazardTrackingModeTracked)))
                from copied in rows.Count is 0 ? IO.pure(unit) : Finished(Pace, stream => from source in Stored(stream)
                                                                                          from placed in stream.Blit(blit => blit.CopyFromBuffer(source.Buffer, source.Offset, read.UsedBy(new GpuCommands(stream)), 0, length))
                                                                                          select placed)
                from held in IO.lift(() => (ReadOnlyMemory<T>)new ReadOnlySpan<T>((void*)read.Buffer.Contents, rows.Count).ToArray())
                select held).Bracket();

        IO<BufferRange> Stored(CommandStream stream)
            => rows switch {
                KernelRows.Held held => IO.lift(() => held.Resource.Buffer(stream.Resources)).Map(buffer => new BufferRange(buffer, (nuint)held.Offset)),
                KernelRows.Stated stated => IO.lift(() => Textures.Leased<byte>(stated.Record.Bytes.Span).Map(stream.Resources.Hold)).Map(static lease => new BufferRange(lease.Buffer)),
                KernelRows.Written => Encoded(stream, None, rows, None, None, [], nameof(KernelRows), scope => scope.Rows(rows).Bind(static buffer =>
                    IO.lift(buffer is BufferRange range ? Fin.Succ(range) : Fault.Of(MetalReason.Missing, nameof(KernelRows)))), static _ => None),
            };
    }

    [Description("A lease the CPU can read in place. A texture private to the GPU is copied once all it was submitted for has ended")]
    public IO<TextureLease> Mapped(TextureLease source)
        => source.Texture is { Buffer.StorageMode: MTLStorageMode.Shared }
            ? IO.lift(() => source.Retain().ToFin(Fault.Of(MetalReason.Missing, source.Shape)))
            : IO.lift(() => Textures.Mapped(source.Shape with { Usage = MTLTextureUsage.ShaderRead })).Transferring(
                target => Finished(GpuPace.Frame, stream => stream.Blit(blit => blit.CopyFromTexture(source.UsedBy(new GpuCommands(stream)), 0, 0, default,
                    new MTLSize(source.Shape.Extent.Width, source.Shape.Extent.Height, 1), target.UsedBy(new GpuCommands(stream)), 0, 0, default))).Map(_ => target),
                static target => IO.lift(target.Dispose));

    // --- [PASSES]

    public IO<Submission> Capture(FilmProcess process, FilmCapture capture, IMTLTexture slices, IMTLTexture layers, Option<IMTLTexture> held = default)
        => from table in IO.lift(process.Table(Gamut.StandardRgb))
           from supported in IO.lift(() => Fault.Unless(slices.Supports(Device, MTLTextureUsage.ShaderRead, MTLTextureType.k2DArray)
               && held.ForAll(prior => prior.Supports(Device, MTLTextureUsage.ShaderRead) && !prior.SharesStorage(layers))
               && layers.Supports(Device, MTLTextureUsage.ShaderWrite) && !slices.SharesStorage(layers), ImagingReason.Unsupported, slices))
           from aligned in IO.lift(() => Fault.Unless(Seq(slices).Concat(held).ForAll(read => (read.Width, read.Height) == (layers.Width, layers.Height)), MetalReason.Mismatch, slices))
           let exposure = KernelRecord.Of(new Film_exposure {
               light = capture.Holding.Map(reflectance: film_light_code.reflectance, radiance: film_light_code.radiance),
               shortest = (float)capture.Shortest.Micrometers, interval = (float)capture.Interval.Micrometers, flicker = capture.Flicker,
           }).Called(ShaderFunction.ImagingFilmExposure)
           from captured in Submitted(Pace, stream =>
               from prepared in Encoded(stream, None, table, None, None, [])
               from issued in exposure.Encode(stream, [Some(layers), None, Some(slices), held, Some(prepared)])
               select issued)
           select captured;

    public IO<Submission> HeightNormals(IMTLTexture heights, Vector2 texelSizeInMeters, IMTLTexture destination, Option<(WrapMode Across, WrapMode Down)> edges = default)
        => from metric in IO.lift(() => Fault.Unless(float.IsNormal(texelSizeInMeters.X) && texelSizeInMeters.X > 0f
               && float.IsNormal(texelSizeInMeters.Y) && texelSizeInMeters.Y > 0f, ImagingReason.Unsupported, texelSizeInMeters))
           let wrap = edges.IfNone((WrapMode.Clamp, WrapMode.Clamp))
           let domain = new Relief_domain { texel_size = texelSizeInMeters, across = wrap.Across.Code, down = wrap.Down.Code }
           from drawn in HeightNormals(new KernelRecord(ShaderFunction.HeightNormals) with { Buffers = [KernelRecord.Rows(domain)] }, [heights], destination)
           select drawn;

    public IO<Submission> HeightNormals(
        IMTLTexture heights, (IMTLTexture Positions, IMTLTexture Charts, IMTLTexture Normals, IMTLTexture Tangents) projection, IMTLTexture destination)
        => from formats in IO.lift(() => Fault.Unless(
               (heights.PixelFormat is MTLPixelFormat.R16Float or MTLPixelFormat.R32Float || ReliefRgba(heights))
               && projection.Positions.PixelFormat is MTLPixelFormat.RGBA32Float && projection.Charts.PixelFormat is MTLPixelFormat.R32Uint
               && ReliefRgba(projection.Normals) && ReliefRgba(projection.Tangents), ImagingReason.Unsupported, projection))
           from drawn in HeightNormals(new KernelRecord(ShaderFunction.HeightNormalsProjected),
               [heights, projection.Positions, projection.Charts, projection.Normals, projection.Tangents], destination)
           select drawn;

    private static bool ReliefRgba(IMTLTexture texture) => texture.PixelFormat is MTLPixelFormat.RGBA16Float or MTLPixelFormat.RGBA32Float;

    private IO<Submission> HeightNormals(KernelRecord operation, Seq<IMTLTexture> inputs, IMTLTexture destination)
        => from supported in IO.lift(() => Fault.Unless(ReliefRgba(destination) && destination.Supports(Device, MTLTextureUsage.ShaderWrite)
               && inputs.ForAll(source => source.Supports(Device, MTLTextureUsage.ShaderRead) && !source.SharesStorage(destination)), ImagingReason.Unsupported, destination))
           from matched in IO.lift(() => Fault.Unless(inputs.ForAll(source => (source.Width, source.Height) == (destination.Width, destination.Height)), MetalReason.Mismatch, destination))
           from drawn in Dispatch(operation, destination, inputs)
           select drawn;

    private IO<Submission> Dispatch(KernelRecord record, IMTLTexture destination, Seq<IMTLTexture> inputs)
        => Submitted(Pace, stream => record.Encode(stream, destination.Cons(inputs).Map(Some)));
}
