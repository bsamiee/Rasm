using System.Collections.Generic;
using System.Diagnostics;
using System.Diagnostics.Metrics;
using System.Drawing;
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
using Rasm.Imaging.Materials;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Traversals;
using TinyEXR;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FrameTextures(IMTLTexture Read, IMTLTexture Write, FrozenDictionary<GuideRole, IMTLTexture> Guides) {
    public Option<UInt128> Content { get; init; }
    public Option<Rectangle> Region { get; init; }
    public GpuPace Pace { get; init; } = GpuPace.Default;
    public FrozenDictionary<GuideRole, UInt128> GuideContents { get; init; } = FrozenDictionary<GuideRole, UInt128>.Empty;

    internal bool Writable(IMTLDevice device)
        => (Write.Drawn ? Write.Supports(device, MTLTextureUsage.RenderTarget)
                : Write.Supports(device, MTLTextureUsage.ShaderWrite) && CommandStream.PresentationFormat(Write.PixelFormat))
            && !Guides.Values.AsIterable().Exists(guide => guide.SharesStorage(Write)) && !Read.SharesStorage(Write);

    internal Option<(IMTLTexture Texture, Option<UInt128> Stamp)> Bound(Work.Supplied work)
        => work.Role.Match(
            Some: role => Optional(Guides.GetValueOrDefault(role)).Map(texture =>
                (texture, GuideContents.TryGetValue(role, out UInt128 digest) ? Some(digest) : Option<UInt128>.None)),
            None: () => Some((Read, Content)));
}

public sealed record FramePixels(PixelExtent Extent) {
    public Option<PixelFrame> Frame { get; init; }
    public HashMap<GuideRole, PixelFrame> Guides { get; init; }
    public GpuPace Pace { get; init; } = GpuPace.Default;

    public static implicit operator FramePixels(PixelExtent extent) => new(extent);

    public static implicit operator FramePixels(PixelFrame frame) => new(frame.Extent) { Frame = frame };
}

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

    private bool _disposed;
    private int _active = 1;

    public IMTLDevice Device { get; }
    public IMTLCommandQueue Queue { get; }
    internal PacedQueue Paced { get; }
    internal PipelineCache Pipelines { get; }
    public TexturePool Textures { get; }
    internal MpsKernelCache MpsKernels { get; }
    internal GraphCache Graphs { get; }
    internal ScalerCache Scalers { get; }
    internal HeldResource<CIContext> Context { get; }
    internal OidnDevice Oidn { get; }

    private PassEncoder(IMTLDevice device, IMTLCommandQueue queue) {
        Device = device;
        Queue = queue;
        Paced = new PacedQueue(queue);
        Pipelines = new PipelineCache(device);
        Textures = new TexturePool(device);
        MpsKernels = new MpsKernelCache(device);
        Graphs = new GraphCache(device);
        Scalers = new ScalerCache(device);
        Context = new HeldResource<CIContext>(() => CoreImageRendering.Context(queue));
        Oidn = new OidnDevice(queue);
    }

    // --- [DEVICES]

    public static IO<PassEncoder> Default
        => IO.lift(static () => Optional(MTLDevice.SystemDefault).ToFin(Fault.Of(MetalReason.Missing, nameof(MTLDevice.SystemDefault)))).Bind(For);

    public static IO<PassEncoder> For(IMTLDevice device) => IO.lift(() => Shared(device));

    private static Fin<PassEncoder> Shared(IMTLDevice device) {
        lock (s_gate) {
            ulong id = device.RegistryId;
            return s_encoders.TryGetValue(id, out PassEncoder? held)
                ? held
                : Optional(device.CreateCommandQueue()).Map(queue => s_encoders[id] = new PassEncoder(device, queue)).ToFin(Fault.Of(MetalReason.Refused, device.Name));
        }
    }

    // --- [FRAMES]

    public IO<MPSCommandBuffer> Encode(PixelPass pass, FrameTextures frame, Option<IProgress<double>> progress = default, Seq<PixelPass.Measured> readings = default)
        => (from buffer in use(Opened(frame.Pace))
            from _ in Encoded(buffer, Some(frame), pass, progress, None, readings.Distinct().Strict())
            select (MPSCommandBuffer)buffer).BracketFail();

    public static IO<Unit> Completed(IMTLCommandBuffer command)
        => IO.liftAsync(environment => CommandStream.SubmitAsync(command, environment.Token)).Bind(static outcome => IO.lift(outcome));

    public static Fin<HashMap<PixelPass.Measured, MeasuredValue>> Measured(MPSCommandBuffer encoded)
        => encoded switch {
            CommandStream stream => stream.Measured(),
            _ => Fault.Of(MetalReason.Missing, encoded.GetType()),
        };

    private IO<CommandStream> Opened(Option<GpuPace> pace = default)
        => IO.lift(() => Retained().Bind(_ => Try.lift(() => Started(pace.IfNone(GpuPace.Default))).Run().MapFail(error => {
            ignore(ReleaseStream());
            return error;
        })));

    private Fin<Unit> Retained() {
        lock (s_gate)
            return _disposed ? Error.New(new ObjectDisposedException(nameof(PassEncoder))) : ignore(Interlocked.Increment(ref _active));
    }

    private Fin<CommandStream> Started(GpuPace pace) {
        using NSAutoreleasePool pool = new();
        return CommandStream.Opened(Queue).Map(first => {
            using (first)
                return new CommandStream(first, new CommandResources(Textures, () => ReleaseStream()), Pipelines, Paced, pace);
        });
    }

    private IO<IMTLTexture> Encoded(
        CommandStream buffer, Option<FrameTextures> frame, PixelPass pass, Option<IProgress<double>> progress, Option<FramePixels> supplied, Seq<PixelPass.Measured> readings)
        => from graph in IO.lift(() => PassGraph.Lowered(pass, readings, Contents, supplied))
           let identified = frame.IsSome ? graph.Identified() : []
           let bound = identified.Choose(entry =>
               from textures in frame
               from input in Optional(entry.Node.Work as Work.Supplied)
               from plane in textures.Bound(input)
               select (entry.Node.Digest, plane.Texture, plane.Stamp, entry.Required)).Strict()
           from valid in bound.Filter(static entry => entry.Required).Find(entry => !entry.Texture.Supports(Device, MTLTextureUsage.ShaderRead)).Match(
               Some: static entry => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported,
                   (entry.Texture.Label, entry.Texture.TextureType, entry.Texture.StorageMode, entry.Texture.Usage))),
               None: static () => IO.pure(unit))
           let known = toHashMap(bound.Choose(static entry => entry.Stamp.Map(value => (entry.Digest, value))))
           let missing = toSeq(bound.Where(static entry => entry.Required && entry.Stamp.IsNone).GroupBy(static entry => entry.Texture.Handle)
               .Select(static repeats => (Keys: toSeq(repeats.Select(static item => item.Digest)).Strict(), repeats.First().Texture))).Strict()
           from contents in missing.IsEmpty ? IO.pure(known) : Digested(missing).Map(digests => known + digests)
           from observed in IO.lift(() => buffer.Resources.Observe(contents))
           let nodes = graph.Compiled(contents, buffer.Resources.Found)
           let operation = JsonNamingPolicy.SnakeCaseLower.ConvertName(frame.IsSome ? nameof(PixelPass.Frame) : nameof(ReadBack))
           from scope in IO.lift(() => {
               buffer.Label = operation;
               CommandScope opened = new(this, buffer, frame, graph, operation, nodes.Count, StartSpan(operation), progress);
               buffer.OnDrop(opened.Drop);
               return opened;
           })
           from root in (from image in scope.Encoded(nodes, pass)
                         from read in readings.MapM(reading => scope.Image(reading).Bind(image => buffer.Reading(reading, image)))
                         select image.Texture).Bracket().MapFail(scope.Abandon)
           from released in IO.lift(scope.Drained)
           from joined in buffer.Joined().MapFail(scope.Abandon)
           from _ in IO.lift(() => scope.Finished(root).MapFail(scope.Abandon))
           select root;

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
        => (from pipeline in use(Pipelines.Kernel(Parameters.NoArguments.Called("texture_digest")))
            from sums in CommandStream.Shared(Device, (nuint)(bound.Count * Unsafe.SizeOf<UInt128>()))
            from buffer in use(IO.lift(() => CommandStream.Opened(Queue)))
            from dispatched in CommandStream.Encoded(() => buffer.ComputeCommandEncoderDispatch(MTLDispatchType.Concurrent), pass => {
                new Span<UInt128>((void*)sums.Contents, bound.Count).Clear();

                IMTLComputePipelineState state = pipeline.Value.State;
                pass.SetComputePipelineState(state);
                MTLSize threadgroup = KernelDispatch.Group(state);
                bound.AsIterable().Iter((entry, at) => {
                    pass.SetTexture(entry.Texture, 0);
                    pass.SetBuffer(sums, (nuint)(at * Unsafe.SizeOf<UInt128>()), 0);
                    pass.DispatchThreads(new MTLSize((nint)entry.Texture.Width, (nint)entry.Texture.Height, 1), threadgroup);
                });
            }, Device.Name)
            from done in Completed(buffer)
            select toHashMap(bound.Map((entry, index) => {
                UInt128 digest = ((UInt128*)sums.Contents)[index];
                return entry.Keys.Map(key => (key, digest));
            }).Flatten())).Bracket();

    // --- [READ_BACKS]

    public static IO<PixelFrame> Rendered(PixelPass pass, FramePixels frame)
        => Default.Bind(encoder => encoder.ReadBack(pass, frame))
            .Bind(read => IO.lift(Fault.Unless(read.Extent == frame.Extent, MetalReason.Mismatch, (read.Extent, frame.Extent)).Map(_ => read)));

    public static IO<MeasuredValue> Measure(PixelPass pass, Measurement measurement)
        => Default.Bind(encoder => encoder.Measured(new PixelPass.Measured(pass, measurement)));

    private IO<MeasuredValue> Measured(PixelPass.Measured reading)
        => Read(reading, None, [reading], static (_, _) => IO.pure(unit),
            (buffer, _) => IO.lift(() => buffer.Measured().Map(values => values[reading])));

    public static IO<ColorTransform> Bake(LutSpace space, int size, Func<PixelPass, PixelPass> chain, Gamut working, ColorEncoding target)
        => from nodes in IO.lift(Nodes(size))
           from extent in IO.lift(TexturePool.Folded(nodes))
           from encoder in Default
           let linear = new ColorEncoding(working, new Transfer.Linear())
           let cube = Computed(extent, nodes, index => {
               (int blue, int plane) = int.DivRem(index, size * size);
               (int green, int red) = int.DivRem(plane, size);
               return new Vector4(red, green, blue, size - 1) / (size - 1);
           })
           let lattice = new PixelPass.Point(cube, ColorTransform.Of([space.Back, space.Encoding.To(linear)]))
           from read in encoder.ReadBack(new PixelPass.Point(chain(lattice), linear.To(target)))
           from table in IO.lift(Lut3D.From(size, Samples(read, nodes), Vector3.Zero, Vector3.One))
           from shaper in space.Into.Steps.IsEmpty ? IO.pure(Seq<ColorTransform>()) : encoder.Shaper(space).Map(static curve => Seq(curve))
           select ColorTransform.Of(shaper.Add(new ColorTransform.Cube(table, LutInterpolation.Tetrahedral)));

    private static Fin<int> Nodes(int size)
        => size < 2 ? Fault.Of(ImagingReason.Range, size)
        : (Int128)size * size * size is var count && count <= (long)TexturePool.MaximumExtent * TexturePool.MaximumExtent ? (int)count
        : Fault.Of(MetalReason.Oversize, (size, count));

    private IO<ColorTransform> Shaper(LutSpace space)
        => from bounds in ReadBack(new PixelPass.Point(Ramp(Statistics.Bounds, Vector4.UnitW, Vector4.One), space.Back))
           from extent in IO.lift(TexturePool.Folded(ushort.MaxValue + 1))
           let low = bounds.View.Span[0, 0]
           let high = bounds.View.Span[0, 1]
           from curve in ReadBack(new PixelPass.Point(Ramp(extent, low, high), space.Into))
           from table in IO.lift(Lut1D.From(Samples(curve, extent.Width * extent.Height), low.AsVector3(), high.AsVector3()))
           select (ColorTransform)new ColorTransform.ChannelCurve(table);

    public IO<PixelFrame> ReadBack(PixelPass pass, Option<FramePixels> supplied = default)
        => Read(pass, supplied, [], static (stream, root) => stream.Copied(root),
            (_, copy) => IO.lift(() => CommandStream.Framed(copy.Shared, copy.Extent, pass.Content)));

    private IO<T> Read<T, TState>(PixelPass pass, Option<FramePixels> supplied, Seq<PixelPass.Measured> readings,
        Func<CommandStream, IMTLTexture, IO<TState>> prepare, Func<CommandStream, TState, IO<T>> collect)
        => (from buffer in use(Opened(supplied.Map(static pixels => pixels.Pace)))
            from root in Encoded(buffer, None, pass, None, supplied, readings)
            from pending in prepare(buffer, root)
            from done in Completed(buffer)
            from value in collect(buffer, pending)
            select value).Bracket();

    public static IO<TextureLease> Mapped(TextureLease source)
        => IO.lift(() => source.Retain().ToFin(Fault.Of(MetalReason.Missing, source.Shape))).Bind(static held =>
            held.Texture is { Buffer.StorageMode: MTLStorageMode.Shared } ? IO.pure(held)
            : use(() => held).Bind(copy => For(copy.Texture.Device).Bind(encoder => encoder.Staged(copy))).Bracket());

    private IO<TextureLease> Staged(TextureLease source)
        => IO.lift(Retained).Using(_ => IO.lift(() => Textures.Mapped(source.Shape with { Usage = MTLTextureUsage.ShaderRead }))
            .Transferring(target =>
                from stream in use(IO.lift(() => CommandStream.Opened(Queue)))
                let extent = source.Shape.Extent
                from encoded in CommandStream.Encoded(() => stream.BlitCommandEncoder,
                    blit => blit.CopyFromTexture(source.Texture, 0, 0, default, new MTLSize(extent.Width, extent.Height, 1), target.Texture, 0, 0, default),
                    source.Shape)
                from copied in Completed(stream).Uninterrupted
                select target,
                static target => IO.lift(target.Dispose)), _ => IO.lift(ReleaseStream));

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

    // --- [PASSES]

    public IO<Unit> Present(IMTLTexture source, IMTLTexture destination, Option<Rectangle> region = default,
        Option<(ColorMetadata Source, ColorMetadata Destination)> color = default)
        => (from stream in use(Opened())
            from transfer in IO.lift(() => stream.Transfer(source, destination, region, color))
            from copied in transfer
            from completed in Completed(stream).Uninterrupted
            select completed).Bracket();

    public IO<Unit> Capture(FilmProcess process, IMTLTexture radiantExposure, IMTLTexture layers)
        => from film in IO.lift(process.Admitted())
           from supported in IO.lift(() => Fault.Unless(radiantExposure.Supports(Device, MTLTextureUsage.ShaderRead, MTLTextureType.k2DArray)
               && layers.Supports(Device, MTLTextureUsage.ShaderWrite) && !radiantExposure.SharesStorage(layers), ImagingReason.Unsupported, radiantExposure))
           from aligned in IO.lift(() => Fault.Unless((radiantExposure.Width, radiantExposure.Height, radiantExposure.ArrayLength)
               == (layers.Width, layers.Height, MediaTypes.film_illuminant_samples), MetalReason.Mismatch, radiantExposure))
           let parameters = Parameters.Of(film.Parameters(Gamut.StandardRgb.Parameters()))
           from captured in Dispatch(parameters.Called("film_spectral_capture", MediaTypes.film_illuminant_samples), [layers], [Some(radiantExposure)])
           select captured;

    public IO<Unit> HeightNormals(IMTLTexture heights, Vector2 texelSizeInMeters, IMTLTexture destination, Option<(WrapMode Across, WrapMode Down)> edges = default)
        => from metric in IO.lift(() => Fault.Unless(float.IsNormal(texelSizeInMeters.X) && texelSizeInMeters.X > 0f
               && float.IsNormal(texelSizeInMeters.Y) && texelSizeInMeters.Y > 0f, ImagingReason.Unsupported, texelSizeInMeters))
           let wrap = edges.IfNone((WrapMode.Clamp, WrapMode.Clamp))
           let parameters = new Height_normals { texel_size = texelSizeInMeters, across = wrap.Across.Code, down = wrap.Down.Code }
           from drawn in HeightNormals(Parameters.Of(parameters).Called(parameters, taps: 4L), [heights], destination)
           select drawn;

    public IO<Unit> HeightNormals(
        IMTLTexture heights, (IMTLTexture Positions, IMTLTexture Charts, IMTLTexture Normals, IMTLTexture Tangents) projection, IMTLTexture destination)
        => from formats in IO.lift(() => Fault.Unless(
               (heights.PixelFormat is MTLPixelFormat.R16Float or MTLPixelFormat.R32Float || ReliefRgba(heights))
               && projection.Positions.PixelFormat is MTLPixelFormat.RGBA32Float && projection.Charts.PixelFormat is MTLPixelFormat.R32Uint
               && ReliefRgba(projection.Normals) && ReliefRgba(projection.Tangents), ImagingReason.Unsupported, projection))
           let name = KernelPrograms.Named(default(Height_normals))
           from drawn in HeightNormals(Parameters.NoArguments.Called($"{name}_projected") with { WorkUnits = 12L },
               [heights, projection.Positions, projection.Charts, projection.Normals, projection.Tangents], destination)
           select drawn;

    private static bool ReliefRgba(IMTLTexture texture) => texture.PixelFormat is MTLPixelFormat.RGBA16Float or MTLPixelFormat.RGBA32Float;

    private IO<Unit> HeightNormals(KernelDispatch operation, Seq<IMTLTexture> inputs, IMTLTexture destination)
        => from supported in IO.lift(() => Fault.Unless(ReliefRgba(destination) && destination.Supports(Device, MTLTextureUsage.ShaderWrite)
               && inputs.ForAll(source => source.Supports(Device, MTLTextureUsage.ShaderRead) && !source.SharesStorage(destination)), ImagingReason.Unsupported, destination))
           from matched in IO.lift(() => Fault.Unless(inputs.ForAll(source => (source.Width, source.Height) == (destination.Width, destination.Height)), MetalReason.Mismatch, destination))
           from drawn in Dispatch(operation, [destination], inputs.Map(Some))
           select drawn;

    internal IO<Unit> Dispatch(KernelDispatch dispatch, Seq<IMTLTexture> destinations, Seq<Option<IMTLTexture>> inputs)
        => (from stream in use(Opened())
            from issued in dispatch.Encode(stream, destinations[0],
                destinations.Tail.Map(Some) + inputs)
            from completed in Completed(stream).Uninterrupted
            select completed).Bracket();

    public IO<IMTLBuffer> AtlasDonors(IMTLTexture properties, PixelExtent extent, float radius) {
        nuint bytes = (nuint)extent.Width * (nuint)extent.Height * sizeof(uint);
        uint squared = uint.CreateSaturating((double)radius * radius);
        return from donors in CommandStream.Shared(Device, bytes)
               from built in (from stream in use(Opened())
                              from offsets in use(IO.lift(() => Textures.Private(bytes)))
                              from sites in use(IO.lift(() => Textures.Private(bytes)))
                              from swept in Threads(stream, "atlas_rows", new MTLSize(extent.Height, 2, 1), extent.Width, squared, 3, [(offsets, 0u)], Some(properties))
                              from located in Threads(stream, "atlas_nearest", new MTLSize(extent.Width, 1, 1), extent.Height, squared, 3,
                                  [(offsets, 0u), (sites, 1u), (donors, 2u)], Some(properties))
                              from completed in Completed(stream).Uninterrupted
                              select completed).Bracket()
               select donors;
    }

    private static IO<Unit> Threads<T>(CommandStream stream, string kernel, MTLSize threads, long units, T values, nuint slot,
        Seq<(IMTLBuffer Buffer, uint Slot)> buffers, Option<IMTLTexture> read = default) where T : unmanaged {
        KernelDispatch dispatch = Parameters.NoArguments.Called(kernel, units);
        return (from pipeline in use(stream.Pipelines.Kernel(dispatch))
                from pieces in IO.lift(dispatch.Pieces(stream, pipeline.Value, new MTLRegion(default, threads)))
                from issued in pieces.IterM(piece => CommandStream.Encoded(() => {
                    ignore(stream.Settled().Spent(kernel, piece.WorkUnits));
                    return stream.RootCommandBuffer.ComputeCommandEncoder;
                }, pass => {
                    pass.SetComputePipelineState(pipeline.Value.State);
                    read.Iter(texture => pass.SetTexture(texture, 0));
                    buffers.Iter(bound => pass.SetBuffer(bound.Buffer, 0, bound.Slot));
                    ArgumentSlots arguments = ArgumentSlots.Of(pass);
                    arguments.Inline([values], slot);
                    arguments.Inline([piece.Origin.x, piece.Origin.y, 0u], ShadingTypes.grid_origin_slot);
                    pass.DispatchThreads(piece.Grid, piece.Group);
                }, kernel))
                select issued).Bracket();
    }

    // --- [POPULATIONS]

    internal unsafe IO<ReadOnlyMemory<population_element>> Emitted(population_emission emission, int tiles, int strata, long units, long neighbors) {
        int threads = checked(tiles * tiles * strata);
        return (from ranks in CommandStream.Shared(Device, (nuint)threads * sizeof(uint))
                from counted in Run("population_count", new MTLSize(tiles, tiles, strata), units, [(ranks, 0u)])
                let found = Offsets(new Span<uint>((void*)ranks.Contents, threads))
                from stored in CommandStream.Shared(Device, nuint.Max(1u, found) * (nuint)sizeof(population_element))
                from draw in CommandStream.Shared(Device, (nuint)sizeof(population_draw))
                from prepared in IO.lift(() => ignore(*(population_draw*)draw.Contents = new population_draw { capacity = found }))
                from written in Run("population_emit", new MTLSize(tiles, tiles, strata), units, [(stored, 0u), (draw, 2u), (ranks, 3u)])
                from parted in emission is { clearance: 0f, contact: 0f } || found is 0u
                    ? IO.pure(unit) : Run("population_part", new MTLSize((nint)found, 1, 1), neighbors, [(stored, 0u), (draw, 2u)])
                select (ReadOnlyMemory<population_element>)toSeq(new ReadOnlySpan<population_element>((void*)stored.Contents, (int)found).ToArray()).Filter(static element => element.share > 0f).ToArray()).Bracket();

        IO<Unit> Run(string kernel, MTLSize grid, long work, Seq<(IMTLBuffer Buffer, uint Slot)> buffers)
            => (from stream in use(Opened())
                from issued in Threads(stream, kernel, grid, work, emission, 1, buffers)
                from completed in Completed(stream).Uninterrupted
                select completed).Bracket();

        static uint Offsets(Span<uint> counts) {
            uint total = 0u;
            foreach (ref uint count in counts)
                (count, total) = (total, checked(total + count));
            return total;
        }
    }

    // --- [CLEANUP]

    internal static void DisposeCached(IMTLDevice device) => Cached(device.RegistryId).Iter(static encoder => encoder.Dispose());

    private static Option<PassEncoder> Cached(ulong id) {
        lock (s_gate)
            return Optional(s_encoders.GetValueOrDefault(id));
    }

    private Unit ReleaseStream() => Interlocked.Decrement(ref _active) is 0 ? DisposeResources() : unit;

    private Unit DisposeResources() {
        using NSAutoreleasePool pool = new();
        return Seq<IDisposable>(Oidn, Scalers, Graphs, MpsKernels, Pipelines, Textures, Context, Queue)
            .Map(static resource => Try.lift(resource.Dispose).Run()).Strict().Traverse(identity).As().Map(static _ => unit).ThrowIfFail();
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

    extension(PixelFrame picture) {
        public IO<PixelFrame> With(params Seq<IEffect> effects)
            => picture.With(new EffectContext(picture.Extent, picture.Content.Encoding.IfNone(ColorEncoding.Srgb).Gamut, DisplayDevice.Srgb), effects);

        public IO<PixelFrame> With(EffectContext context, params Seq<IEffect> effects)
            => from placed in IO.lift(effects.Map(static (effect, index) => (Effect: effect, Id: new Guid(index + 1, 0, 0, new byte[8]))).Traverse(static row
                   => row.Effect.Placed(EffectCatalog.Standard, row.Id).ToFin(Fault.Of(ImagingReason.Missing, row.Effect.GetType()))).As())
               from chain in IO.lift(EffectChain.Validated(placed))
               let stated = picture.Content.Encoding.IfNone(ColorEncoding.Srgb)
               from graph in chain.Graph(new PixelPass.Point(PixelPass.Of(picture), stated.To(context.Encoding)), context, EffectFiles.Create())
               from drawn in PassEncoder.Rendered(new PixelPass.Point(graph.Root, graph.Context.Encoding.To(stated)), picture)
               select drawn.As(drawn.Content.Encoded(Some(stated)));
    }
}
