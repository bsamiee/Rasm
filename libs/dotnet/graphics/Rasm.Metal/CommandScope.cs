using System.Buffers.Binary;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Runtime.CompilerServices;
using CommunityToolkit.HighPerformance.Buffers;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Telemetry;
using Rasm.Traversals;
using TinyEXR;

namespace Rasm.Metal;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CommandScope {

    private readonly Option<FrameTextures> _frame;
    private readonly PassGraph _graph;
    private readonly CommandStream _stream;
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
        PassEncoder encoder, CommandStream buffer, Option<FrameTextures> frame, PassGraph graph, string operation, int stages, Activity? span, Option<IProgress<double>> progress) {
        Encoder = encoder;
        _stream = buffer;
        _frame = frame;
        _graph = graph;
        _operation = operation;
        _stages = stages;
        _progress = progress;
        _span = span;
        _signal = progress.IsSome ? encoder.Device.CreateSharedEvent() : null;
    }

    internal PassEncoder Encoder { get; }

    internal CommandStream Settled() => _stream.Settled();

    // --- [IMAGES]

    internal IO<MPSImage> Image(PixelPass pass)
        => IO.lift(() => _graph.Digest(pass).Bind(digest => _encoded.TryGetValue(digest, out MPSImage? image) ? Fin.Succ(image) : Fault.Of(MetalReason.Missing,
            ShaderCalls.Named(pass))));

    internal IO<MPSTemporaryImage> Temporary(PixelExtent extent, int readers, int channels)
        => IO.lift(TexturePool.Bounded(extent)).Map(bounded => {
            using NSAutoreleasePool pool = new();
            MPSTemporaryImage image = TexturePool.Temporary(_stream, bounded, readers, channels);
            _temporaries.Add(image);
            return image;
        });

    internal IO<MPSTemporaryImage> Scratch(PixelExtent extent, int channels = 4)
        => Temporary(extent, int.MaxValue, channels).Bind(static image => use(() => image, static held => IO.lift(held.Free)));

    internal IO<MPSTemporaryImage> Chain(PixelExtent extent, MPSTemporaryImage prior, Func<MPSTemporaryImage, MPSTemporaryImage, IO<Unit>> step)
        => from next in Scratch(extent)
           from encoded in step(prior, next)
           from freed in IO.lift(prior.Free)
           select next;

    internal IO<IMTLBuffer> Rented(nuint length) => IO.lift(() => _stream.Claim.Buffer(length));

    internal IO<IMTLTexture> Rented(Func<MTLTextureDescriptor> shape)
        => IO.lift(() => {
            using MTLTextureDescriptor descriptor = shape();
            return _stream.Claim.Texture(descriptor);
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

    internal IO<Unit> Dispatch<T>(T values, MPSImage destination, Seq<MPSImage> inputs, long workUnits = 1L) where T : unmanaged
        => Dispatch(ShaderCalls.Kernel(new PixelKernel<T>(values) { Taps = workUnits }), destination, inputs);

    internal IO<Unit> Dispatch(string entry, MPSImage destination, Seq<MPSImage> inputs, long workUnits = 1L)
        => Dispatch(new KernelDispatch(typeof(CommandScope).Assembly, entry, Parameters.NoArguments) { WorkUnits = workUnits }, destination, inputs);

    internal IO<Unit> Dispatch(
        KernelDispatch dispatch, MPSImage destination, Seq<MPSImage> inputs, Option<IMTLBuffer> inputBuffer = default, Option<PixelExtent> codedExtent = default,
        ReadOnlyMemory<float> inlineWeights = default, Seq<MPSImage> additionalDestinations = default)
        => use(IO.lift(() => Encoder.Pipelines.Kernel(dispatch.Library, dispatch.Function)))
            .Bind(pipeline => Dispatched(pipeline.Value, dispatch, destination, inputs, codedExtent, inputBuffer, inlineWeights, additionalDestinations)).Bracket();

    internal IO<Unit> Encode<T>(MPSImageEdgeMode edge, Func<IMTLDevice, T> create, MPSImage source, MPSImage destination, PixelExtent? window = null) where T
        : MPSUnaryImageKernel {
        long taps = window is null ? 1L : (long)window.Width * window.Height;
        return Tiled(destination, taps).Map(regions => Encoder.MpsKernels.Encode(Settled(), edge, window, create, source, destination, regions, taps));
    }

    internal IO<Unit> Encode(MPSUnaryImageKernel kernel, MPSImage source, MPSImage destination, long taps = 1L)
        => Tiled(destination, taps).Map(regions => MpsKernelCache.Encoded(kernel, Settled(), source, destination, regions, taps));

    internal IO<Unit> Copy(MPSImage source, MPSImage destination, PixelExtent extent)
        => Copy(destination, [(source, new Rectangle(0, 0, extent.Width, extent.Height), Point.Empty)]);

    internal IO<Unit> Copy(MPSImage destination, Seq<(MPSImage Source, Rectangle Region, Point Place)> parts)
        => IO.lift(() => {
            using NSAutoreleasePool pool = new();
            using IMTLCommandBuffer root = Settled().RootCommandBuffer;
            return Optional(root.BlitCommandEncoder).ToFin(Fault.Of(MetalReason.Refused, nameof(Copy))).Map(blit => {
                using (blit) {
                    parts.Iter(part => blit.CopyFromTexture(
                        part.Source.Texture, 0, 0, new MTLOrigin(part.Region.X, part.Region.Y, 0), new MTLSize(part.Region.Width, part.Region.Height, 1),
                        destination.Texture, 0, 0, new MTLOrigin(part.Place.X, part.Place.Y, 0)));
                    blit.EndEncoding();
                }

                return unit;
            });
        });

    private static IO<Seq<MTLRegion>> Tiled(MPSImage destination, long taps) => IO.lift(CommandStream.Regions(destination.Width, destination.Height, taps, new MTLSize(1, 1, 1)));

    // --- [NODES]

    internal IO<MPSImage> Encoded(Seq<Node> nodes, PixelPass root)
        => toSeq(nodes.Index()).MapM(entry => Encoded(entry.Item, entry.Index, entry.Item.Inputs.Map(input => _encoded[input]))).Bind(_ => Image(root));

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
        CommandStream stream = Settled();
        Option<(double GpuStart, double ScheduleStart)> firstTimes = stream.FirstTimes;
        return stream.OnCommit(root, _frame, Encoder.Pipelines, done => {
            Fin<Unit> outcome = CommandStream.Outcome(done);
            _stream.Claim.Completed(outcome.IsSucc);
            _ = Interlocked.Or(ref _abandoned, outcome.IsSucc ? 0 : 1);
            (double gpuStart, double scheduleStart) = firstTimes.IfNone((done.GpuStartTime, done.KernelStartTime));
            double gpu = double.Max(done.GpuEndTime - gpuStart, 0d);
            double schedule = double.Max(done.KernelEndTime - scheduleStart, 0d);
            PassEncoder.RecordMetrics(gpu, schedule, outcome.IsSucc, _operation);
            using (Activity? active = Interlocked.Exchange(ref _span, value: null)) {
                _ = active?.SetTag("metal.device", Encoder.Device.Name).SetTag("metal.stages", _stages).SetTag("metal.gpu.duration_s", gpu)
                    .SetTag("metal.schedule.duration_s", schedule);
                ignore(outcome.IfFail(error => active.Failed(error)));
            }

            Interlocked.Exchange(ref _signal, value: null)?.Dispose();
        });
    }

    private IO<MPSImage> Encoded(Node node, int stage, Seq<MPSImage> inputs)
        => from counts in IO.lift(() => Pin(inputs))
           from image in Encoded(node)
           from _ in IO.lift(() => Release(counts))
           from placed in IO.lift(() => Recorded(node.Digest, image, stage))
           select placed;

    private IO<MPSImage> Encoded(Node node)
        => node.Work switch {
            Work.Frame frame => Bound(frame, nameof(Work.Frame)),
            Work.Guide guide => Bound(guide, guide.Role),
            Work.Data data => Uploaded(node, data.Source).Bind(static texture => texture.Wrap()),
            Work.Cached cached => cached.Texture.Wrap(),
            Work.FusedChain chain => Transform(node, chain.Source, (source, destination) => Stitched(chain.Steps, source, destination)),
            Work.Kernel kernel => Encoded(node, kernel),
            Work.Filtered { Pass: var pass } => Transform(node, pass.Input, extent => Filtering.Extent(pass.Filter, extent), (source, destination) =>
                Filtering.Encode(this, pass.Filter, source, destination)),
            Work.Measured measured => Transform(
                node, measured.Input, extent => Statistics.Extent(measured.Measurement, extent), (source, destination) => Statistics.Encode(this,
                    measured.Measurement, source, destination)),
            Work.Convolved { Pass: var pass } => Transform(
                node, pass.Input, (source, destination) => Image(pass.Spread).Bind(spread => Fourier.Convolved(this, source, spread, pass, destination))),
            Work.Optical optical => Transform(node, optical.Input, (source, destination) => Fourier.Optical(this, optical, source, destination)),
            Work.Speckled speckled => Generated(node, new TensorImage(speckled.Extent, 4), destination => Fourier.Speckled(this, speckled, destination)),
            Work.Veiled veiled => Generated(node, Fourier.Layout(veiled.Extent), destination => Fourier.Veiled(this, veiled, destination)),
            Work.Diffracted diffracted => Generated(node, Fourier.Layout(diffracted.Extent), destination => Fourier.Diffracted(this, diffracted, destination)),
            Work.Sorted { Pass: var pass } => Transform(node, pass.Input, (source, destination) => Sorting.Sorted(this, pass.Order, source, destination)),
            Work.Palettized palettized => Transform(
                node, palettized.Input, (source, destination) => CoreImageRendering.Palettized(this, palettized.Palette, palettized.Dither, source, destination)),
            Work.Glyphs { Field: var field } => Generated(node, new TensorImage(field.Extent, 4), destination => CoreImageRendering.Glyphs(this, field, destination)),
            Work.Denoised { Pass: var pass } => Transform(node, pass.Input, (source, destination) => Denoiser.Denoised(this, pass, source, destination)),
            Work.Upscaled { Pass: var pass } => Transform(node, pass.Input, _ => pass.Extent, (source, destination) => Upscaling.Encode(this, pass, source, destination)),
        };

    private IO<MPSImage> Encoded(Node node, Work.Kernel kernel)
        => from textures in kernel.Textures.MapM(Image)
           from extent in kernel.Extent.Match(Some: static stated => IO.pure(stated), None: () => Extent(textures[0]))
           from destination in Destination(node, extent)
           from dispatched in kernel.Tables.MapM(Table).Bind(tables => EncodeKernel(kernel, extent, destination, textures + tables)).Bracket()
           select destination;

    private IO<MPSImage> Generated(Node node, TensorImage shape, Func<MPSImage, IO<Unit>> encode)
        => Destination(node, shape).Bind(destination => encode(destination).Map(_ => destination));

    private IO<MPSImage> Transform(Node node, PixelPass input, Func<MPSImage, MPSImage, IO<Unit>> encode) => Transform(node, input, Fin.Succ, encode);

    private IO<MPSImage> Transform(Node node, PixelPass input, Func<PixelExtent, Fin<PixelExtent>> sized, Func<MPSImage, MPSImage, IO<Unit>> encode)
        => from source in Image(input)
           from extent in Extent(source)
           from size in IO.lift(sized(extent))
           from destination in Destination(node, size)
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
            Settled().EncodeSignal(shared, value);
        });

    // --- [READ_COUNTS]

    private Seq<(MPSTemporaryImage Image, nuint Count)> Pin(Seq<MPSImage> inputs) {
        Seq<(MPSTemporaryImage Image, nuint Count)> counts = toSeq(inputs.OfType<MPSTemporaryImage>()).Distinct().Map(static image => (Image: image,
            Count: image.ReadCount)).Strict();
        counts.Iter(static entry => entry.Image.ReadCount = int.MaxValue);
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
        => node.Key.Match(
            Some: key => IO.lift(() => Encoder.Textures.Persistent(shape.Extent, shape.Channels).Map(texture => _stream.Claim.Made(key, texture, node.Ancestors, node.Stamps)))
                .Bind(static texture => texture.Wrap()),
            None: () => node.Readers > 0
                ? Temporary(shape.Extent, node.Readers, shape.Channels).Map(static image => (MPSImage)image)
                : IO.lift(() => _stream.Claim.Texture(shape.Extent, shape.Channels)).Bind(static texture => texture.Wrap()));

    private IO<MPSImage> Bound(Work.Supplied work, object subject)
        => IO.lift(_frame.Bind(textures => textures.Bound(work)).ToFin(Fault.Of(MetalReason.Missing, subject))).Bind(static found => found.Texture.Wrap());

    private static IO<PixelExtent> Extent(MPSImage image) => IO.lift(PixelExtent.Validated((int)image.Width, (int)image.Height));

    // --- [TEXTURES]

    private IO<IMTLTexture> Content(TextureKey key, IO<IMTLTexture> made)
        => IO.lift(() => _stream.Claim.Found(key)).Bind(found => found.Match(Some: static texture => IO.pure(texture), None: () => made.Map(texture =>
            _stream.Claim.Made(key, texture))));

    private IO<IMTLTexture> Uploaded(Node node, ImageSource source)
        => Content(node.Key.IfNone(TextureKey.Pass(node.Digest)), source switch {
            ImageSource.Frame held => IO.lift(() => Encoder.Textures.Uploaded(held.Data)),
            ImageSource.File file => ImageDecoding.Read(file.Path, file.Layer).Bind(decoded => IO.lift(Encoder.Textures.Uploaded(decoded.As(file.Content
                .IfNone(decoded.Content))))),
        });

    internal IO<MPSImage> Table(PixelTable table) => Table(table, TexturePool.Digest(table), Encoder.Textures.Uploaded);

    private IO<MPSImage> Table<T>(T table, UInt128 digest, Func<T, Fin<IMTLTexture>> uploaded)
        => Content(new TextureKey(typeof(T), digest), IO.lift(() => uploaded(table))).Bind(static texture => texture.Wrap());

    private IO<Seq<(int Offset, MPSImage Image)>> Handles(Seq<Binding> bindings) => bindings.MapM(binding => Handle(binding.Source).Map(image => (binding.Offset, image)));

    private IO<MPSImage> Handle(TextureBinding source)
        => source switch {
            PixelPass pass => Image(pass),
            MPSImage image => IO.pure(image),
            TextureBinding.Texels texels => Table(texels, TexturePool.Digest(texels), Encoder.Textures.Uploaded),
            Lut3D lattice => Table(lattice, TexturePool.Digest(lattice), Encoder.Textures.Uploaded),
            Lut1D curve => Table(curve, TexturePool.Digest(curve), Encoder.Textures.Uploaded),
        };

    // --- [ENCODING]

    private IO<Unit> Stitched(Seq<KernelDispatch> steps, MPSImage source, MPSImage destination) {
        Seq<string> functions = steps.Map(static step => step.Function).Strict();
        KernelDispatch dispatch = Parameters.NoArguments.Record(steps.Map(static step => step.Parameters)).Called(string.Join(' ', functions));
        return Encoder.Pipelines.Run(functions).Bind(pipeline => Dispatched(pipeline.Value, dispatch, destination, [source])).Bracket();
    }

    private IO<Unit> EncodeKernel(Work.Kernel kernel, PixelExtent extent, MPSImage destination, Seq<MPSImage> inputs)
        => kernel.Coded.Match(
            Some: coded => coded.Resampling.Match(
                Some: steps => (coded.Extent == extent, inputs[0].Texture.PixelFormat == destination.Texture.PixelFormat, steps.Into.IsEmpty) switch {
                    (true, true, _) => Copy(inputs[0], destination, extent),
                    (true, false, _) => Dispatch(kernel.Dispatch with { WorkUnits = 1L }, destination, inputs),
                    (false, _, true) => Dispatch(kernel.Dispatch, destination, inputs, codedExtent: Some(coded.Extent)),
                    (false, _, false) =>
                        from signal in Temporary(extent, 1, 4)
                        from encoded in Stitched(steps.Into, inputs[0], signal)
                        from resized in Temporary(extent, 1, 4)
                        from sampled in Dispatch(kernel.Dispatch, resized, [signal], codedExtent: Some(coded.Extent))
                        from decoded in Stitched(steps.Back, resized, destination)
                        select decoded,
                },
                None: () => Dispatch(kernel.Dispatch, destination, inputs, codedExtent: Some(coded.Extent))),
            None: () => Dispatch(kernel.Dispatch, destination, inputs));

    private IO<Unit> Dispatched(
        IMTLComputePipelineState pipeline, KernelDispatch dispatch, MPSImage destination, Seq<MPSImage> inputs, Option<PixelExtent> codedExtent = default,
        Option<IMTLBuffer> inputBuffer = default, ReadOnlyMemory<float> inlineWeights = default, Seq<MPSImage> additionalDestinations = default)
        => (from pieces in IO.lift(Pieces(pipeline, dispatch, destination, codedExtent))
            from handles in Handles(dispatch.Parameters.Bindings)
            from bytes in use(() => Arguments(dispatch.Parameters, handles))
            from arguments in Argument<byte>(bytes.Memory, 0)
            from weights in inlineWeights.IsEmpty ? IO.pure<Action<IMTLComputeCommandEncoder>>(pass => inputBuffer.Iter(input => pass.SetBuffer(input, 0, 2)))
                : Argument(inlineWeights, 2)
            from issued in IO.lift(() => Issued(dispatch, pipeline, pieces, destination.Cons(additionalDestinations) + inputs, handles.Map(static handle =>
                handle.Image), arguments + weights))
            from _ in IO.lift(() => (inputs + handles.Map(static handle => handle.Image)).Distinct().Iter(image => Read(image)))
            select unit).Bracket();

    private static Fin<Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long WorkUnits)>> Pieces(
        IMTLComputePipelineState pipeline, KernelDispatch dispatch, MPSImage destination, Option<PixelExtent> codedExtent) {
        (nint lanes, nint rows) = ((nint)pipeline.ThreadExecutionWidth, (nint)(pipeline.MaxTotalThreadsPerThreadgroup / pipeline.ThreadExecutionWidth));
        MTLSize threads = dispatch.Vertical ? new MTLSize(rows, lanes, 1) : new MTLSize(lanes, rows, 1);
        (nuint width, nuint height) = (destination.Width, destination.Height);
        return dispatch.Tile.Match<Fin<Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long WorkUnits)>>>(
            Some: tile => {
                MTLSize grid = new(((nint)width - 1) / dispatch.Block.Width + 1, ((nint)height - 1) / dispatch.Block.Height + 1, 1);
                return Seq((ImmutableArray<byte>.Empty, grid, tile, dispatch.WorkUnits));
            },
            None: () =>
                from covered in codedExtent.Match(
                    Some: coded => TexturePool.Bounded(coded).Map(extent => (
                        Work: CodecWork(extent, width, height, dispatch.WorkUnits, threads), Width: PaddedLength(width, threads.Width),
                            Height: PaddedLength(height, threads.Height))),
                    None: () => (Work: dispatch.WorkUnits, Width: width, Height: height))
                from regions in CommandStream.Regions(covered.Width, covered.Height, covered.Work, threads)
                select regions.Map(region => (
                    Bound: Parameters.Of(new metal_grid_origin { x = (uint)region.Origin.X, y = (uint)region.Origin.Y }).Bytes,
                    Grid: new MTLSize(nint.Min(region.Size.Width, (nint)width - region.Origin.X), nint.Min(region.Size.Height, (nint)height - region.Origin.Y), 1),
                    Group: threads,
                    WorkUnits: region.Size.Width * region.Size.Height * covered.Work)));
    }

    private static nuint PaddedLength(nuint extent, nint lanes) => extent <= (nuint)lanes ? extent : (extent + (nuint)lanes - 1) / (nuint)lanes * (nuint)lanes;

    private static long CodecWork(PixelExtent coded, nuint width, nuint height, long work, MTLSize group) {
        (long columns, long rows) = (long.Min((long)width, group.Width), long.Min((long)height, group.Height));
        (long paddedColumns, long boxColumns, long tentColumns) = CodecSpan((long)width, coded.Width, columns, 32);
        (long paddedRows, long boxRows, long tentRows) = CodecSpan((long)height, coded.Height, rows, 16);
        Int128 threads = (Int128)columns * rows;
        Int128 groupWork = (Int128)paddedColumns * paddedRows * work + Math.BigMul(boxColumns, boxRows);
        return long.CreateSaturating((groupWork + threads - 1) / threads + Math.BigMul(tentColumns, tentRows));
    }

    private static (long Padded, long Box, long Tent) CodecSpan(long frame, long coded, long lanes, long mcu) {
        long reach = (coded + frame - 1) / frame;
        long tentTaps = 2 * reach + 1;
        long codedIntervals = ((lanes - 1) * coded + frame - 1) / frame;
        long taps = long.Min(coded, codedIntervals + tentTaps);
        long padded = Blocks(mcu) * mcu;
        long boxTaps = long.Max(1, frame / coded) + 1;
        return (padded, padded * boxTaps, Blocks(8) * tentTaps);

        long Blocks(long block) => long.Min((coded + block - 1) / block, (taps + 2 * block - 2) / block);
    }

    private static MemoryOwner<byte> Arguments(Parameters parameters, Seq<(int Offset, MPSImage Image)> handles) {
        MemoryOwner<byte> bytes = MemoryOwner<byte>.Allocate((int.Max(parameters.Bytes.Length,
            Parameters.s_span) + Parameters.s_span - 1) / Parameters.s_span * Parameters.s_span, AllocationMode.Clear);
        parameters.Bytes.AsSpan().CopyTo(bytes.Span);
        handles.Iter(handle => BinaryPrimitives.WriteUInt64LittleEndian(bytes.Span[handle.Offset..], handle.Image.Texture.GpuResourceId.Impl));
        return bytes;
    }

    private IO<Action<IMTLComputeCommandEncoder>> Argument<T>(ReadOnlyMemory<T> values, nuint slot) where T : unmanaged
        => (long)values.Length * Unsafe.SizeOf<T>() <= 4096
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
        KernelDispatch dispatch, IMTLComputePipelineState pipeline, Seq<(ImmutableArray<byte> Bound, MTLSize Grid, MTLSize Group, long WorkUnits)> pieces,
        Seq<MPSImage> images, Seq<MPSImage> handles, Action<IMTLComputeCommandEncoder> bindBuffers) {
        using NSAutoreleasePool pool = new();
        Seq<(IMTLTexture Texture, nuint Index)> slots = images.Map(static (image, index) => (image.Texture, (nuint)index)).Strict();
        Seq<IMTLTexture> resident = handles.Map(static image => image.Texture).Strict();
        return pieces.TraverseM(piece => _stream.Dispatching(dispatch.Function, piece.WorkUnits).Map(pass => {
            pass.InsertDebugSignpost(dispatch.Function);
            pass.SetComputePipelineState(pipeline);
            bindBuffers(pass);
            dispatch.ThreadgroupMemory.IfSome(length => pass.SetThreadgroupMemoryLength(length, 0));
            slots.Iter(slot => pass.SetTexture(slot.Texture, slot.Index));
            resident.Iter(texture => pass.UseResource(texture, MTLResourceUsage.Read));
            _ = dispatch.Tile.IsSome
                ? DispatchGroups(pass, piece.Grid, piece.Group)
                : DispatchThreads(pass, piece.Bound.AsSpan(), piece.Grid, piece.Group);
            return unit;
        })).As().Map(static _ => unit);
    }

    private static Unit DispatchGroups(IMTLComputeCommandEncoder pass, MTLSize grid, MTLSize group) {
        pass.DispatchThreadgroups(grid, group);
        return unit;
    }

    private static Unit DispatchThreads(IMTLComputeCommandEncoder pass, ReadOnlySpan<byte> bound, MTLSize grid, MTLSize group) {
        Inlined(pass, bound, 1);
        pass.DispatchThreads(grid, group);
        return unit;
    }
}
