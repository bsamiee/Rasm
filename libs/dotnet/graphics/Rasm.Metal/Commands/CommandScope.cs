using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;
using Rasm.Metal.Textures;
using Rasm.Traversals;
using TinyEXR;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CommandScope {
    private readonly Option<FrameTextures> _frame;
    private readonly PictureGraph _graph;
    private readonly string _operation;
    private readonly int _stages;
    private readonly Option<IProgress<double>> _progress;
    private Activity? _span;
    private IMTLSharedEvent? _signal;
    private TemporalFrame? _temporal;
    private int _abandoned;
    private readonly Dictionary<UInt128, MPSImage> _encoded = [];
    private Seq<(MPSTemporaryImage Image, nuint Count)> _pinned;
    private Option<(UInt128 Digest, IMTLTexture Target)> _published;
    private Option<IO<Unit>> _publishing;
    private List<MPSImage> _images = [];

    internal MetalRenderer Renderer { get; }

    internal CommandStream Stream { get; }

    internal CommandScope(
        MetalRenderer renderer, CommandStream buffer, Option<FrameTextures> frame, PictureGraph graph, string operation, int stages, Activity? span, Option<IProgress<double>> progress) {
        Renderer = renderer;
        Stream = buffer;
        _frame = frame;
        _graph = graph;
        _operation = operation;
        _stages = stages;
        _progress = progress;
        _span = span;
        _signal = progress.IsSome ? renderer.Device.CreateSharedEvent() : null;
    }

    // --- [IMAGES]

    internal IO<MPSImage> Image(Picture pass)
        => IO.lift(() => _graph.Digest(pass).Bind(digest => _encoded.TryGetValue(digest, out MPSImage? image) ? Fin.Succ(image) : Fault.Of(MetalReason.Missing,
            KernelPrograms.Named(pass))));

    internal IO<MPSTemporaryImage> Temporary(PixelExtent extent, int readers, int channels,
        MPSImageFeatureChannelFormat format = MPSImageFeatureChannelFormat.Float32)
        => IO.lift(TexturePool.Bounded(extent)).Map(bounded => {
            using NSAutoreleasePool pool = new();
            return Owned(TexturePool.Temporary(Stream, bounded, readers, channels, format));
        });

    internal IO<MPSImage> Wrap(IMTLTexture texture)
        => IO.lift(() => PixelExtent.Validated((int)texture.Width, (int)texture.Height).Bind(TexturePool.Bounded).Map(_ => Owned(new MPSImage(texture, texture.PixelFormat switch {
            MTLPixelFormat.R32Float or MTLPixelFormat.R16Float => 1u,
            MTLPixelFormat.RG32Float or MTLPixelFormat.RG16Float => 2u,
            _ => 4 * texture.ArrayLength,
        }))));

    private T Owned<T>(T image) where T : MPSImage {
        _images.Add(image);
        return image;
    }

    internal IO<MPSTemporaryImage> Scratch(PixelExtent extent, int channels = 4, MPSImageFeatureChannelFormat format = MPSImageFeatureChannelFormat.Float32)
        => Temporary(extent, int.MaxValue, channels, format).Bind(static image => use(() => image, static held => IO.lift(held.Free)));

    internal IO<MPSTemporaryImage> Chain(PixelExtent extent, MPSTemporaryImage prior, Func<MPSTemporaryImage, MPSTemporaryImage, IO<Unit>> step,
        MPSImageFeatureChannelFormat format = MPSImageFeatureChannelFormat.Float32, int channels = 4)
        => from next in Scratch(extent, channels, format)
           from encoded in step(prior, next)
           from freed in IO.lift(prior.Free)
           select next;

    internal IO<IMTLBuffer> Rented(nuint length) => IO.lift(() => Stream.Resources.Buffer(length));

    internal IO<IMTLTexture> Rented(Func<MTLTextureDescriptor> shape)
        => IO.lift(() => {
            using MTLTextureDescriptor descriptor = shape();
            return Stream.Resources.Texture(descriptor);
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

    // --- [NODES]

    internal IO<MPSImage> Encoded(Seq<Node> nodes, Picture root)
        => IO.lift(() =>
                from kept in _frame.Traverse(textures => textures.Kept(Stream.Resources).Map(_ => Stream.After(textures.Waits))).As()
                from begun in Begun(nodes.Filter(static node => node.Work is Work.Render { Stable: false }).Count)
                from digest in _graph.Digest(root)
                select ignore(_published = _frame
                    .Filter(textures => textures.Region.IsNone && !nodes.Exists(node => node.Inputs.Exists(input => input == digest)) && textures.Writable(Renderer.Device))
                    .Map(textures => (digest, textures.Write.Texture))))
            .Bind(_ => nodes.Index().IterM(entry => Encoded(entry.Item, entry.Index).Map(static _ => unit)))
            .Bind(_ => Image(root));

    private Fin<Unit> Begun(int steps)
        => (_frame.Bind(static textures => textures.History) || (steps > 0 ? Some(Stream.Resources.Hold(new TemporalHistory())) : None))
            .Traverse(history => history.Begin(steps, _frame.Exists(static textures => textures.Reset))).As()
            .Map(begun => begun.Iter(frame => _temporal = frame));

    internal IO<(T State, bool Continues)> Step<TKey, T>(TKey key, Func<Fin<T>> create) where TKey : notnull where T : IDisposable
        => IO.lift(() => Optional(_temporal).ToFin(Fault.Of(MetalReason.Missing, nameof(TemporalHistory)))
            .Bind(frame => frame.Step(key, _ => create()))
            .Map(found => (State: Stream.Resources.Hold(found.State).Value, found.Continues)));

    private Unit Ended(bool completed) => Optional(Interlocked.Exchange(ref _temporal, value: null)).Iter(frame => frame.Ended(completed));

    internal Unit Drained() => _publishing.IsSome ? unit : ReleaseImages();

    internal Error Abandon(Error error) {
        Volatile.Write(ref _abandoned, 1);
        ignore(Ended(completed: false));
        using (Activity? active = Interlocked.Exchange(ref _span, value: null))
            _ = active.Failed(error);
        return error;
    }

    internal void Drop() {
        Volatile.Write(ref _abandoned, 1);
        ignore(Ended(completed: false));
        Interlocked.Exchange(ref _span, value: null)?.Dispose();
        Interlocked.Exchange(ref _signal, value: null)?.Dispose();
        ignore(ReleaseImages());
    }

    internal Fin<Unit> Finished(IMTLTexture root) {
        CommandStream stream = Stream.Settled();
        return stream.Output(_publishing.Map(work => work.Map(_ => ReleaseImages())), root, _frame, (timing, outcome) => {
            _ = Interlocked.Or(ref _abandoned, outcome.IsSucc ? 0 : 1);
            ignore(Ended(outcome.IsSucc));
            ignore(_frame.Iter(static textures => textures.Raised()));
            using IMTLSharedEvent? signal = Interlocked.Exchange(ref _signal, value: null);
            using Activity? active = Interlocked.Exchange(ref _span, value: null);
            (double gpuStart, double scheduleStart) = stream.FirstTimes.IfNone((timing.GpuStart, timing.ScheduleStart));
            double gpu = double.Max(timing.GpuEnd - gpuStart, 0d);
            double schedule = double.Max(timing.ScheduleEnd - scheduleStart, 0d);
            MetalRenderer.RecordMetrics(gpu, schedule, outcome.IsSucc, _operation);
            _ = active?.SetTag("metal.device", Renderer.Device.Name).SetTag("metal.stages", _stages).SetTag("metal.gpu.duration_s", gpu)
                .SetTag("metal.schedule.duration_s", schedule);
            ignore(outcome.IfFail(error => active.Failed(error)));
        });
    }

    private IO<MPSImage> Encoded(Node node, int stage)
        => from pins in IO.lift(() => Pin(node.Inputs))
           from image in Encoded(node).Ensuring(IO.lift(() => Unpin(node)))
           select Recorded(node.Digest, image, stage);

    private IO<MPSImage> Encoded(Node node)
        => node.Work switch {
            Work.Supplied supplied => Bound(supplied),
            Work.Data data => Uploaded(node, data.Source).Bind(Wrap),
            Work.Cached cached => Wrap(cached.Texture),
            Work.FusedChain chain => Image(chain.Source).Bind(source => Published(node, source).Match(
                Some: target => Wrap(target).Bind(destination => Stitched(chain.Steps, source, destination, Deferred).Map(_ => destination)),
                None: () => Transform(node, chain.Source, Fin.Succ, (read, destination) => Stitched(chain.Steps, read, destination, identity)))),
            Work.Layers layers => Transform(node, layers.Backdrop, Fin.Succ, (backdrop, destination) =>
                layers.Drawn.MapM(step => Image(step.Layer).Map(image => (step.Blend, Layer: image))).Bind(drawn => Layered(drawn, backdrop, destination))),
            Work.Kernel kernel =>
                from textures in kernel.Textures.MapM(Image)
                from extent in kernel.Extent.Match(Some: static stated => IO.pure(stated), None: () => IO.lift(textures[0].Dimensions))
                from image in Produced(node, new TensorImage(extent, 4), destination =>
                    kernel.Tables.MapM(Table).Bind(tables => Dispatch(kernel.Dispatch, destination, textures + tables)).Bracket())
                select image,
            Work.Render render => render.Encode(this, node),
        };

    private Option<IMTLTexture> Published(Node node, MPSImage source)
        => _published.Filter(output => node.Key.IsNone && output.Digest == node.Digest && (output.Target.Width, output.Target.Height) == (source.Width, source.Height))
            .Map(static output => output.Target);

    private IO<Unit> Deferred(IO<Unit> work) => IO.lift(() => ignore(_publishing = Some(work)));

    internal IO<MPSImage> Produced(Node node, TensorImage shape, Func<MPSImage, IO<Unit>> encode)
        => node.Key.Match(
            Some: key => IO.lift(() => Renderer.Textures.Leased(shape.Extent, shape.Channels, node.Work.Target).Map(texture => Stream.Resources.Made(key, texture, node.Ancestors, node.Stamps))).Bind(Wrap),
            None: () => node.Readers > 0
                ? Temporary(shape.Extent, node.Readers, shape.Channels).Map<MPSImage>(static image => image)
                : IO.lift(() => Stream.Resources.Texture(shape.Extent, shape.Channels, node.Work.Target)).Bind(Wrap))
            .Bind(destination => encode(destination).Map(_ => destination));

    internal IO<MPSImage> Transform(Node node, Picture input, Func<PixelExtent, Fin<PixelExtent>> sized, Func<MPSImage, MPSImage, IO<Unit>> encode)
        => from source in Image(input)
           from extent in IO.lift(source.Dimensions)
           from size in IO.lift(sized(extent))
           from image in Produced(node, new TensorImage(size, 4), destination => encode(source, destination))
           select image;

    private MPSImage Recorded(UInt128 digest, MPSImage image, int stage) {
        _encoded[digest] = image;
        Optional(_signal).Iter(shared => {
            ulong value = (ulong)(stage + 1);
            double fraction = (double)value / _stages;
            shared.NotifyListener(MTLSharedEventListener.SharedListener, value, (_, _) =>
                _progress.Filter(_ => Volatile.Read(ref _abandoned) is 0).Iter(reporter => reporter.Report(fraction)));
            Stream.Settled().EncodeSignal(shared, value);
        });
        return image;
    }

    // --- [READ_COUNTS]

    private Unit Pin(Seq<UInt128> inputs) {
        _pinned = toSeq(inputs.Map(input => _encoded[input]).OfType<MPSTemporaryImage>()).Distinct()
            .Map(static image => (Image: image, Count: image.ReadCount)).Strict();
        return _pinned.Iter(static entry => entry.Image.ReadCount = int.MaxValue);
    }

    private Unit Unpin(Node node) {
        Seq<(MPSTemporaryImage Image, nuint Count)> pins = _pinned;
        bool deferred = _publishing.IsSome && _published.Exists(output => output.Digest == node.Digest);
        _pinned = [];
        return pins.Iter(entry => entry.Image.ReadCount = entry.Count - (deferred ? 0u : 1u));
    }

    private Unit Read(MPSImage image)
        => image is MPSTemporaryImage temporary && !_pinned.Exists(pin => ReferenceEquals(pin.Image, temporary)) && temporary.ReadCount is > 0 and var reads
            ? ignore(temporary.ReadCount = reads - 1)
            : unit;

    // --- [TEXTURES]

    private IO<MPSImage> Bound(Work.Supplied work)
        => IO.lift(_frame.Bind(textures => textures.Bound(work)).ToFin(Fault.Of(MetalReason.Missing,
            work.Role.Match<object>(Some: static role => role, None: static () => nameof(Picture.Frame))))).Bind(found => Wrap(found.Texture));

    private IO<IMTLTexture> Content(TextureKey key, IO<TextureLease> made)
        => IO.lift(() => Stream.Resources.Found(key)).Bind(found => found.Match(Some: static texture => IO.pure(texture), None: () => made.Map(texture =>
            Stream.Resources.Made(key, texture))));

    private IO<IMTLTexture> Uploaded(Node node, ImageSource source)
        => Content(node.Key.IfNone(TextureKey.Pass(node.Digest)), source switch {
            ImageSource.Frame held => IO.lift(() => Renderer.Textures.Leased(held.Data)),
            ImageSource.File file => ImageFile.Read(file.Path, file.Layer).Bind(decoded => IO.lift(() => Renderer.Textures.Leased(decoded.As(file.Content
                .IfNone(decoded.Content))))),
        });

    internal IO<MPSImage> Table(PixelTable table) => Table(table, TextureCache.Digest(table), Renderer.Textures.Leased);

    private IO<MPSImage> Table<T>(T table, UInt128 digest, Func<T, Fin<TextureLease>> uploaded) => Content(new TextureKey(typeof(T), digest), IO.lift(() => uploaded(table))).Bind(Wrap);

    private IO<MPSImage> Handle(TextureBinding source)
        => source switch {
            Picture pass => Image(pass),
            MPSImage image => IO.pure(image),
            Fin<PixelTable> table => IO.lift(table).Bind(Table),
            Lut3D lattice => Table(lattice, TextureCache.Digest(lattice), Renderer.Textures.Leased),
            Lut1D curve => Table(curve, TextureCache.Digest(curve), Renderer.Textures.Leased),
        };

    // --- [ENCODING]

    internal IO<Unit> Dispatch<T>(T values, MPSImage destination, Seq<MPSImage> inputs, long workUnits = 1L) where T : unmanaged
        => Dispatch(KernelPrograms.Kernel(values, workUnits), destination, inputs);

    internal IO<Unit> Dispatch(string entry, MPSImage destination, Seq<MPSImage> inputs, long workUnits = 1L)
        => Dispatch(new KernelDispatch(typeof(CommandScope).Assembly, entry, Parameters.NoArguments) { WorkUnits = workUnits }, destination, inputs);

    internal IO<Unit> Dispatch(
        KernelDispatch dispatch, MPSImage destination, Seq<MPSImage> inputs, Option<IMTLBuffer> inputBuffer = default,
        ReadOnlyMemory<float> inlineWeights = default, Seq<MPSImage> additionalDestinations = default)
        => Reading([dispatch], inputs, handles => dispatch.Encode(
            Stream, destination.Texture,
            (additionalDestinations + inputs).Map(static image => Some(image.Texture)), handles[0], inputBuffer, inlineWeights));

    internal IO<Unit> DispatchSlots(
        KernelDispatch dispatch, MPSImage destination, Seq<Option<MPSImage>> slots, ReadOnlyMemory<float> inlineWeights = default,
        Option<IMTLBuffer> inputBuffer = default, Option<MTLSize> grid = default)
        => Reading([dispatch], slots.Choose(identity).Strict(), handles => dispatch.Encode(
            Stream, destination.Texture,
            slots.Map(static slot => slot.Map(static image => image.Texture)), handles[0], inputBuffer, inlineWeights,
            grid.Map(static size => new MTLRegion(default, size))));

    internal IO<Unit> Encode<T>(MPSImageEdgeMode edge, Func<IMTLDevice, T> create, MPSImage source, MPSImage destination) where T : MPSUnaryImageKernel
        => Encode(edge, unit, (device, _) => create(device), source, destination);

    internal IO<Unit> Encode<T, TParameters>(
        MPSImageEdgeMode edge, TParameters parameters, Func<IMTLDevice, TParameters, T> create, MPSImage source, MPSImage destination)
        where T : MPSUnaryImageKernel where TParameters : notnull {
        WorkKey work = new(typeof(T).Name, (UInt128)unchecked((uint)parameters.GetHashCode()));
        return IO.lift(() => Renderer.MpsKernels.Encode(Stream.Settled(), work, edge, parameters, create, source, destination));
    }

    internal IO<Unit> Encode(MPSUnaryImageKernel kernel, MPSImage source, MPSImage destination, UInt128 settings = default)
        => IO.lift(() => MpsKernelCache.Encoded(kernel, Stream.Settled(), new WorkKey(kernel.GetType().Name, settings), source, destination));

    internal IO<Unit> Copy(MPSImage source, MPSImage destination, PixelExtent extent) => Copy(destination, [(source, new Rectangle(0, 0, extent.Width, extent.Height), Point.Empty)]);

    internal IO<Unit> Copy(MPSImage destination, Seq<(MPSImage Source, Rectangle Region, Point Place)> parts)
        => Stream.Blit(blit => parts.Iter(part => blit.CopyFromTexture(
            part.Source.Texture, 0, 0, new MTLOrigin(part.Region.X, part.Region.Y, 0), new MTLSize(part.Region.Width, part.Region.Height, 1),
            destination.Texture, 0, 0, new MTLOrigin(part.Place.X, part.Place.Y, 0))));

    private IO<Unit> Stitched(Seq<KernelDispatch> steps, MPSImage source, MPSImage destination, Func<IO<Unit>, IO<Unit>> issue) {
        KernelDispatch dispatch = KernelPrograms.Stitched(steps);
        bool drawn = destination.Texture.Drawn;
        IO<Unit> compiled = drawn
            ? use(Stream.Pipelines.Drawing(dispatch, destination.PixelFormat)).Map(static _ => unit).Bracket()
            : use(Stream.Pipelines.Kernel(dispatch)).Map(static _ => unit).Bracket();
        return compiled.Bind(_ => Reading([dispatch], [source], handles => issue(drawn
            ? KernelDispatch.Draw(Stream, destination.Texture, [(dispatch, source.Texture, handles[0])])
            : dispatch.Encode(Stream, destination.Texture, [Some(source.Texture)], handles[0]))));
    }

    internal IO<Unit> Layered(Seq<(KernelDispatch Blend, MPSImage Layer)> layers, MPSImage backdrop, MPSImage destination)
        => Reading(layers.Map(static layer => layer.Blend), backdrop.Cons(layers.Map(static layer => layer.Layer)), handles =>
            KernelDispatch.Draw(Stream, destination.Texture, layers.Map((layer, index) =>
                (layer.Blend, layer.Layer.Texture, index is 0 ? handles[index].Add((PixelKernels.GroundOffset, backdrop.Texture)) : handles[index]))));

    private IO<Seq<(int Offset, MPSImage Image)>> Handles(KernelDispatch dispatch)
        => dispatch.Parameters.Bindings.MapM(binding => Handle(binding.Source).Map(image => (binding.Offset, Image: image)));

    private IO<Unit> Reading(Seq<KernelDispatch> steps, Seq<MPSImage> inputs, Func<Seq<Seq<(int Offset, IMTLTexture Texture)>>, IO<Unit>> encode)
        => from handles in steps.MapM(Handles)
           from issued in encode(handles.Map(static held => held.Map(static handle => (handle.Offset, handle.Image.Texture))))
           from _ in IO.lift(() => (inputs + handles.Bind(static held => held.Map(static handle => handle.Image))).Distinct().Iter(image => Read(image)))
           select issued;
}
