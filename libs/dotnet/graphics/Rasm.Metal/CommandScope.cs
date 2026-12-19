using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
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
    private readonly string _operation;
    private readonly int _stages;
    private readonly Option<IProgress<double>> _progress;
    private Activity? _span;
    private IMTLSharedEvent? _signal;
    private int _abandoned;
    private readonly Dictionary<UInt128, MPSImage> _encoded = [];
    private Seq<(MPSTemporaryImage Image, nuint Count)> _pinned;
    private List<MPSImage> _images = [];

    internal CommandScope(
        PassEncoder encoder, CommandStream buffer, Option<FrameTextures> frame, PassGraph graph, string operation, int stages, Activity? span, Option<IProgress<double>> progress) {
        Encoder = encoder;
        Stream = buffer;
        _frame = frame;
        _graph = graph;
        _operation = operation;
        _stages = stages;
        _progress = progress;
        _span = span;
        _signal = progress.IsSome ? encoder.Device.CreateSharedEvent() : null;
    }

    internal PassEncoder Encoder { get; }

    internal CommandStream Stream { get; }

    // --- [IMAGES]

    internal IO<MPSImage> Image(PixelPass pass)
        => IO.lift(() => _graph.Digest(pass).Bind(digest => _encoded.TryGetValue(digest, out MPSImage? image) ? Fin.Succ(image) : Fault.Of(MetalReason.Missing,
            ShaderCalls.Named(pass))));

    internal IO<MPSTemporaryImage> Temporary(PixelExtent extent, int readers, int channels)
        => IO.lift(TexturePool.Bounded(extent)).Map(bounded => {
            using NSAutoreleasePool pool = new();
            return Owned(TexturePool.Temporary(Stream, bounded, readers, channels));
        });

    internal IO<MPSImage> Wrap(IMTLTexture texture)
        => IO.lift(() => Owned(new MPSImage(texture, texture.PixelFormat is MTLPixelFormat.R32Float or MTLPixelFormat.R16Float ? 1u : 4 * texture.ArrayLength)));

    private T Owned<T>(T image) where T : MPSImage {
        _images.Add(image);
        return image;
    }

    internal IO<MPSTemporaryImage> Scratch(PixelExtent extent, int channels = 4) => Temporary(extent, int.MaxValue, channels).Bind(static image => use(() => image, static held => IO.lift(held.Free)));

    internal IO<MPSTemporaryImage> Chain(PixelExtent extent, MPSTemporaryImage prior, Func<MPSTemporaryImage, MPSTemporaryImage, IO<Unit>> step)
        => from next in Scratch(extent)
           from encoded in step(prior, next)
           from freed in IO.lift(prior.Free)
           select next;

    internal IO<IMTLBuffer> Rented(nuint length) => IO.lift(() => Stream.Claim.Buffer(length));

    internal IO<IMTLTexture> Rented(Func<MTLTextureDescriptor> shape)
        => IO.lift(() => {
            using MTLTextureDescriptor descriptor = shape();
            return Stream.Claim.Texture(descriptor);
        });

    internal Unit ReleaseImages() {
        using NSAutoreleasePool pool = new();
        List<MPSImage> images = _images;
        _images = [];
        images.ForEach(static image => {
            ignore(image is MPSTemporaryImage temporary ? temporary.Free() : unit);
            image.Dispose();
        });
        return unit;
    }

    internal IO<Unit> Dispatch<T>(T values, MPSImage destination, Seq<MPSImage> inputs, long workUnits = 1L) where T : unmanaged
        => Dispatch(ShaderCalls.Kernel(values, workUnits), destination, inputs);

    internal IO<Unit> Dispatch(string entry, MPSImage destination, Seq<MPSImage> inputs, long workUnits = 1L)
        => Dispatch(new KernelDispatch(typeof(CommandScope).Assembly, entry, Parameters.NoArguments) { WorkUnits = workUnits }, destination, inputs);

    internal IO<Unit> Dispatch(
        KernelDispatch dispatch, MPSImage destination, Seq<MPSImage> inputs, Option<IMTLBuffer> inputBuffer = default, Option<PixelExtent> codedExtent = default,
        ReadOnlyMemory<float> inlineWeights = default, Seq<MPSImage> additionalDestinations = default)
        => use(IO.lift(() => Encoder.Pipelines.Kernel(dispatch.Library, dispatch.Function)))
            .Bind(pipeline => Dispatched(pipeline.Value, dispatch, destination, inputs, codedExtent, inputBuffer, inlineWeights, additionalDestinations)).Bracket();

    internal IO<Unit> Encode<T>(MPSImageEdgeMode edge, Func<IMTLDevice, T> create, MPSImage source, MPSImage destination) where T : MPSUnaryImageKernel
        => Encode(edge, unit, (device, _) => create(device), source, destination);

    internal IO<Unit> Encode<T, TParameters>(
        MPSImageEdgeMode edge, TParameters parameters, Func<IMTLDevice, TParameters, T> create, MPSImage source, MPSImage destination, PixelExtent? window = null)
        where T : MPSUnaryImageKernel where TParameters : notnull {
        long taps = window is null ? 1L : (long)window.Width * window.Height;
        return Tiled(destination, taps).Map(regions => Encoder.MpsKernels.Encode(Stream.Settled(), edge, parameters, create, source, destination, regions, taps));
    }

    internal IO<Unit> Encode(MPSUnaryImageKernel kernel, MPSImage source, MPSImage destination, long taps = 1L)
        => Tiled(destination, taps).Map(regions => MpsKernelCache.Encoded(kernel, Stream.Settled(), source, destination, regions, taps));

    internal IO<Unit> Copy(MPSImage source, MPSImage destination, PixelExtent extent) => Copy(destination, [(source, new Rectangle(0, 0, extent.Width, extent.Height), Point.Empty)]);

    internal IO<Unit> Copy(MPSImage destination, Seq<(MPSImage Source, Rectangle Region, Point Place)> parts)
        => Stream.Blit(blit => parts.Iter(part => blit.CopyFromTexture(
            part.Source.Texture, 0, 0, new MTLOrigin(part.Region.X, part.Region.Y, 0), new MTLSize(part.Region.Width, part.Region.Height, 1),
            destination.Texture, 0, 0, new MTLOrigin(part.Place.X, part.Place.Y, 0))));

    private static IO<Seq<MTLRegion>> Tiled(MPSImage destination, long taps) => IO.lift(CommandStream.Regions(destination.Width, destination.Height, taps, new MTLSize(1, 1, 1)));

    // --- [NODES]

    internal IO<MPSImage> Encoded(Seq<Node> nodes, PixelPass root)
        => toSeq(nodes.Index()).MapM(entry => Encoded(entry.Item, entry.Index)).Bind(_ => Image(root));

    internal Error Abandon(Error error) {
        Volatile.Write(ref _abandoned, 1);
        using (Activity? active = Interlocked.Exchange(ref _span, value: null))
            _ = active.Failed(error);
        return error;
    }

    internal void Drop() {
        Volatile.Write(ref _abandoned, 1);
        Interlocked.Exchange(ref _span, value: null)?.Dispose();
        Interlocked.Exchange(ref _signal, value: null)?.Dispose();
        ignore(ReleaseImages());
    }

    internal Fin<Unit> Finished(IMTLTexture root) {
        CommandStream stream = Stream.Settled();
        Option<(double GpuStart, double ScheduleStart)> firstTimes = stream.FirstTimes;
        return stream.OnCommit(root, _frame, Encoder.Pipelines, done => {
            Fin<Unit> outcome = CommandStream.Outcome(done);
            Stream.Claim.Completed(outcome.IsSucc);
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

    private IO<MPSImage> Encoded(Node node, int stage)
        => from pins in IO.lift(() => Pin(node.Inputs))
           from image in Encoded(node).Ensuring(IO.lift(Unpin))
           select Recorded(node.Digest, image, stage);

    private IO<MPSImage> Encoded(Node node)
        => node.Work switch {
            Work.Supplied supplied => Bound(supplied),
            Work.Data data => Uploaded(node, data.Source).Bind(Wrap),
            Work.Cached cached => Wrap(cached.Texture),
            Work.FusedChain chain => Transform(node, chain.Source, (source, destination) => Stitched(chain.Steps, source, destination)),
            Work.Kernel kernel => Encoded(node, kernel),
            Work.Filtered { Pass: var pass } => Transform(node, pass.Input, extent => Filtering.Extent(pass.Filter, extent), (source, destination) =>
                Filtering.Encode(this, pass.Filter, source, destination)),
            Work.Measured measured => Transform(
                node, measured.Input, extent => Statistics.Extent(measured.Measurement, extent), (source, destination) => Statistics.Encode(this,
                    measured, source, destination)),
            Work.Convolved { Pass: var pass } => Transform(
                node, pass.Input, (source, destination) => Image(pass.Spread).Bind(spread => Fourier.Convolved(this, source, spread, pass, destination))),
            Work.Optical optical => Transform(node, optical.Input, (source, destination) => Fourier.Optical(this, optical, source, destination)),
            Work.Speckled speckled => Produced(node, new TensorImage(speckled.Extent, 4), destination => Fourier.Speckled(this, speckled, destination)),
            Work.Veiled veiled => Produced(node, Fourier.Layout(veiled.Extent), destination => Fourier.Veiled(this, veiled, destination)),
            Work.Diffracted diffracted => Produced(node, Fourier.Layout(diffracted.Extent), destination => Fourier.Diffracted(this, diffracted, destination)),
            Work.Sorted { Pass: var pass } => Transform(node, pass.Input, (source, destination) => Sorting.Sorted(this, pass.Order, source, destination)),
            Work.Palettized palettized => Transform(
                node, palettized.Input, (source, destination) => CoreImageRendering.Palettized(this, palettized.Palette, palettized.Dither, source, destination)),
            Work.Glyphs { Field: var field } => Produced(node, new TensorImage(field.Extent, 4), destination => CoreImageRendering.Glyphs(this, field, destination)),
            Work.Denoised { Pass: var pass } => Transform(node, pass.Input, (source, destination) => Denoiser.Denoised(this, pass, source, destination)),
            Work.Upscaled { Pass: var pass } => Transform(node, pass.Input, _ => pass.Extent, (source, destination) => Upscaling.Encode(this, pass, source, destination)),
        };

    private IO<MPSImage> Encoded(Node node, Work.Kernel kernel)
        => from textures in kernel.Textures.MapM(Image)
           from extent in kernel.Extent.Match(Some: static stated => IO.pure(stated), None: () => Extent(textures[0]))
           from image in Produced(node, new TensorImage(extent, 4), destination =>
               kernel.Tables.MapM(Table).Bind(tables => EncodeKernel(kernel, extent, destination, textures + tables)).Bracket())
           select image;

    private IO<MPSImage> Produced(Node node, TensorImage shape, Func<MPSImage, IO<Unit>> encode)
        => node.Key.Match(
            Some: key => IO.lift(() => Encoder.Textures.Persistent(shape.Extent, shape.Channels).Map(texture => Stream.Claim.Made(key, texture, node.Ancestors, node.Stamps))).Bind(Wrap),
            None: () => node.Readers > 0
                ? Temporary(shape.Extent, node.Readers, shape.Channels).Map<MPSImage>(static image => image)
                : IO.lift(() => Stream.Claim.Texture(shape.Extent, shape.Channels)).Bind(Wrap))
            .Bind(destination => encode(destination).Map(_ => destination));

    private IO<MPSImage> Transform(Node node, PixelPass input, Func<MPSImage, MPSImage, IO<Unit>> encode) => Transform(node, input, Fin.Succ, encode);

    private IO<MPSImage> Transform(Node node, PixelPass input, Func<PixelExtent, Fin<PixelExtent>> sized, Func<MPSImage, MPSImage, IO<Unit>> encode)
        => from source in Image(input)
           from extent in Extent(source)
           from size in IO.lift(sized(extent))
           from image in Produced(node, new TensorImage(size, 4), destination => encode(source, destination))
           select image;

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
            Stream.Settled().EncodeSignal(shared, value);
        });

    // --- [READ_COUNTS]

    private Unit Pin(Seq<UInt128> inputs) {
        _pinned = toSeq(inputs.Map(input => _encoded[input]).OfType<MPSTemporaryImage>()).Distinct()
            .Map(static image => (Image: image, Count: image.ReadCount)).Strict();
        return _pinned.Iter(static entry => entry.Image.ReadCount = int.MaxValue);
    }

    private Unit Unpin() {
        Seq<(MPSTemporaryImage Image, nuint Count)> pins = _pinned;
        _pinned = [];
        return pins.Iter(static entry => entry.Image.ReadCount = entry.Count - 1);
    }

    private Unit Read(MPSImage image)
        => image is MPSTemporaryImage temporary && !_pinned.Exists(pin => ReferenceEquals(pin.Image, temporary)) && temporary.ReadCount is > 0 and var reads
            ? ignore(temporary.ReadCount = reads - 1)
            : unit;

    private static IO<PixelExtent> Extent(MPSImage image) => IO.lift(PixelExtent.Validated((int)image.Width, (int)image.Height));

    // --- [TEXTURES]

    private IO<MPSImage> Bound(Work.Supplied work)
        => IO.lift(_frame.Bind(textures => textures.Bound(work)).ToFin(Fault.Of(MetalReason.Missing, work switch {
            Work.Frame => nameof(Work.Frame),
            Work.Guide guide => guide.Role,
        }))).Bind(found => Wrap(found.Texture));

    private IO<IMTLTexture> Content(TextureKey key, IO<IMTLTexture> made)
        => IO.lift(() => Stream.Claim.Found(key)).Bind(found => found.Match(Some: static texture => IO.pure(texture), None: () => made.Map(texture =>
            Stream.Claim.Made(key, texture))));

    private IO<IMTLTexture> Uploaded(Node node, ImageSource source)
        => Content(node.Key.IfNone(TextureKey.Pass(node.Digest)), source switch {
            ImageSource.Frame held => IO.lift(() => Encoder.Textures.Uploaded(held.Data)),
            ImageSource.File file => ImageDecoding.Read(file.Path, file.Layer).Bind(decoded => IO.lift(Encoder.Textures.Uploaded(decoded.As(file.Content
                .IfNone(decoded.Content))))),
        });

    internal IO<MPSImage> Table(PixelTable table) => Table(table, TexturePool.Digest(table), Encoder.Textures.Uploaded);

    private IO<MPSImage> Table<T>(T table, UInt128 digest, Func<T, Fin<IMTLTexture>> uploaded) => Content(new TextureKey(typeof(T), digest), IO.lift(() => uploaded(table))).Bind(Wrap);

    private IO<MPSImage> Handle(TextureBinding source)
        => source switch {
            PixelPass pass => Image(pass),
            MPSImage image => IO.pure(image),
            Fin<PixelTable> table => IO.lift(table).Bind(Table),
            Lut3D lattice => Table(lattice, TexturePool.Digest(lattice), Encoder.Textures.Uploaded),
            Lut1D curve => Table(curve, TexturePool.Digest(curve), Encoder.Textures.Uploaded),
        };

    // --- [ENCODING]

    private IO<Unit> Stitched(Seq<KernelDispatch> steps, MPSImage source, MPSImage destination) {
        Seq<string> functions = steps.Map(static step => step.Function).Strict();
        KernelDispatch dispatch = Parameters.NoArguments.Record(steps.Map(static step => step.Parameters)).Called(string.Join(' ', functions)) with {
            WorkUnits = steps.Sum(static step => step.WorkUnits),
        };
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
        => from handles in dispatch.Parameters.Bindings.MapM(binding => Handle(binding.Source).Map(image => (binding.Offset, Image: image)))
           let slots = (destination.Cons(additionalDestinations) + inputs).Map(static image => image.Texture)
           from issued in dispatch.Encode(
               Stream, pipeline, slots,
               handles.Map(static binding => (binding.Offset, binding.Image.Texture)), codedExtent, inputBuffer, inlineWeights)
           from _ in IO.lift(() => (inputs + handles.Map(static handle => handle.Image)).Distinct().Iter(image => Read(image)))
           select issued;
}
