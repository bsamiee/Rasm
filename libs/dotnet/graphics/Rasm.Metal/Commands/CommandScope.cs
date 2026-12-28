using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO.Hashing;
using System.Runtime.CompilerServices;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Frames;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;
using Rasm.Metal.Textures;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using TinyEXR;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly union RunOutput(TextureLease, IMTLTexture, BufferRange);

internal readonly union Made(MPSImage, IMTLTexture, BufferRange, Seq<RunOutput>);

internal sealed class CommandScope {
    private readonly Option<FrameOrder> _order;
    private readonly Option<FrameTextures> _frame;
    private readonly PictureGraph _graph;
    private readonly string _operation;
    private readonly int _stages;
    private readonly Option<IProgress<double>> _progress;
    private Activity? _span;
    private IMTLSharedEvent? _signal;
    private TemporalFrame? _temporal;
    private int _abandoned;
    private readonly Dictionary<UInt128, Made> _made = [];
    private readonly Dictionary<NativeHandle, ulong> _versions = [];
    private HashMap<UInt128, int> _readers;
    private Seq<(MPSTemporaryImage Image, nuint Count)> _pinned;
    private Option<(UInt128 Digest, IMTLTexture Target)> _published;
    private Option<(UInt128 Digest, MPSImage Image)> _given;
    private Option<IO<Unit>> _publishing;
    private List<MPSImage> _images = [];

    internal MetalRenderer Renderer { get; }

    internal CommandStream Stream { get; }

    [Description("Stream that rests before the picture this scope makes, with the digest of that picture")]
    internal Option<(UInt128 Digest, GraphicsStream Stream)> Coding { get; init; }

    internal CommandScope(
        MetalRenderer renderer, CommandStream buffer, Option<FrameOrder> order, PictureGraph graph, string operation, int stages, Activity? span, Option<IProgress<double>> progress) {
        Renderer = renderer;
        Stream = buffer;
        _order = order;
        _frame = order.Bind(static held => held.Textures);
        _graph = graph;
        _operation = operation;
        _stages = stages;
        _progress = progress;
        _span = span;
        _signal = progress.IsSome ? renderer.Device.CreateSharedEvent() : null;
    }

    // --- [IMAGES]

    internal IO<MPSImage> Image(Picture pass)
        => Found(pass).Bind(found => found.Made switch {
            MPSImage image => IO.pure(image),
            IMTLTexture texture => Wrap(texture).Map(image => {
                _made[found.Digest] = new Made(image);
                return image;
            }),
            BufferRange or Seq<RunOutput> => IO.fail<MPSImage>(Fault.Of(ImagingReason.Unsupported, pass.GetType())),
        });

    [Description("Texture behind a picture in the format it has, for reads that take no image")]
    internal IO<IMTLTexture> Texture(KernelResource read)
        => read is Picture.Image { Source: PixelSource.Held held }
            ? IO.lift(() => held.Resource.Texture(Stream.Resources))
            : Found(read).Bind(found => IO.lift(found.Made switch {
                MPSImage image => Fin.Succ(image.Texture),
                IMTLTexture texture => Fin.Succ(texture),
                BufferRange or Seq<RunOutput> => Fault.Of(ImagingReason.Unsupported, read.GetType()),
            }));

    private IO<(UInt128 Digest, Made Made)> Found(KernelResource read)
        => IO.lift(() => _graph.Digest(read).Bind(digest => _made.TryGetValue(digest, out Made made) ? Fin.Succ((digest, made)) : Fault.Of(MetalReason.Missing, read.GetType())));

    internal IO<MPSTemporaryImage> Temporary(PixelExtent extent, int readers, int channels,
        MPSImageFeatureChannelFormat format = MPSImageFeatureChannelFormat.Float32)
        => IO.lift(TexturePool.Bounded(extent)).Map(bounded => {
            using NSAutoreleasePool pool = new();
            return Owned(TexturePool.Temporary(Stream, bounded, readers, channels, format));
        });

    internal IO<MPSImage> Wrap(IMTLTexture texture)
        => IO.lift(() => Fault.Unless(texture.PixelFormat is not MTLPixelFormat.R32Uint, ImagingReason.Unsupported, texture.PixelFormat)
            .Bind(_ => PixelExtent.Validated((int)texture.Width, (int)texture.Height)).Bind(TexturePool.Bounded).Map(_ => Owned(new MPSImage(texture, texture.PixelFormat switch {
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

    internal IO<Seq<MPSImage>> Slices(MPSImage image)
        => image.FeatureChannels is 4
            ? IO.pure(Seq(image))
            : Range(0, (int)image.FeatureChannels / 4).MapM(slice =>
                use(IO.lift(() => Optional(image.Texture.CreateTextureView(image.PixelFormat, MTLTextureType.k2D, new NSRange(0, 1), new NSRange(slice, 1)))
                    .ToFin(Fault.Of(MetalReason.Refused, (image.FeatureChannels, slice)))))
                   .Bind(Wrap));

    [Description("A picture with its smaller copies, for a plan that reads them. One that has them stays as it is")]
    internal IO<MPSImage> Leveled(Picture picture)
        => Image(picture).Bind(image => image.Texture.MipmapLevelCount > 1 ? IO.pure(image) : Leveled(Seq(image), MTLTextureType.k2D));

    [Description("Images of one size in one texture, each with its smaller copies")]
    internal IO<MPSImage> Leveled(Seq<MPSImage> images, MTLTextureType type)
        => from size in IO.lift(images[0].Dimensions)
           from stack in Rented(() => new MTLTextureDescriptor {
               TextureType = type, PixelFormat = MTLPixelFormat.RGBA16Float, Width = (nuint)size.Width, Height = (nuint)size.Height, ArrayLength = (nuint)images.Count,
               MipmapLevelCount = (nuint)(int.Log2(int.Max(size.Width, size.Height)) + 1), StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
           })
           from drawn in images.Map((image, slice) => Copied(image, stack, slice)).IterM(identity)
           from reduced in when(stack.MipmapLevelCount > 1, Stream.Blit(blit => blit.GenerateMipmaps(stack))).As()
           from wrapped in Wrap(stack)
           select wrapped;

    private IO<Unit> Copied(MPSImage image, IMTLTexture stack, int slice)
        => from view in use(IO.lift(() => Optional(stack.CreateTextureView(stack.PixelFormat, MTLTextureType.k2D, new NSRange(0, 1), new NSRange(slice, 1)))
               .ToFin(Fault.Of(MetalReason.Refused, (stack.ArrayLength, slice)))))
           from plane in Wrap(view)
           from copied in Dispatch(new KernelRecord(ShaderFunction.ImagingPresentCopy), plane, [Some(image)])
           select copied;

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

    internal IO<Unit> Encoded(Seq<Node> nodes, GraphItem root)
        => IO.lift(() =>
                from kept in _order.Traverse(held => held.Kept(Stream.Resources).Map(_ => Stream.After(held.Waits))).As()
                from begun in Begun(nodes.Filter(static node => node.Work is Work.Render { Stable: false } or Work.Planned { Plan.Kept.IsSome: true }).Count)
                let counted = _readers = toHashMap(nodes.Filter(static node => node.Key.IsNone).Map(static node => (node.Digest, node.Readers)))
                from digest in _graph.Digest(root)
                select ignore(_published = _frame
                    .Filter(textures => textures.Region.IsNone && !nodes.Exists(node => node.Inputs.Exists(input => input == digest)) && textures.Writable(Renderer.Device))
                    .Map(textures => (digest, textures.Write.Texture))))
            .Bind(_ => nodes.Index().IterM(entry => Encoded(entry.Item, entry.Index)));

    private Fin<Unit> Begun(int steps)
        => (_order.Bind(static held => held.History).Map(history => (History: history, Lent: Stream.Purpose is CommandPurpose.Lent ? Some(Stream.RootCommandBuffer) : None))
                || (steps > 0 ? Some((History: Stream.Resources.Hold(new TemporalHistory()), Lent: Option<IMTLCommandBuffer>.None)) : None))
            .Traverse(row => row.History.Begin(steps, _order.Exists(static held => held.Reset), row.Lent)).As()
            .Map(begun => begun.Iter(frame => _temporal = frame));

    internal IO<(T State, bool Continues)> Step<TKey, T>(TKey key, Func<Fin<T>> create) where TKey : notnull where T : IDisposable
        => IO.lift(() => Optional(_temporal).ToFin(Fault.Of(MetalReason.Missing, nameof(TemporalHistory)))
            .Bind(frame => frame.Step(key, _ => create()))
            .Map(found => (State: Stream.Resources.Hold(found.State).Value, found.Continues)));

    [Description("Seconds of a step's own clock since the frame before, either way. 0 where it doesn't go on from one")]
    internal IO<double> Elapsed(object key, double seconds) => Step(key, static () => Fin.Succ(new StepClock())).Map(held => held.State.Passed(seconds, held.Continues));

    [Description("What a step keeps from frame to frame, empty where it doesn't continue")]
    internal IO<GraphicsStream> Kept(object key)
        => Coding.Match(Some: static coded => IO.pure(coded.Stream), None: () =>
            from held in Step(key, GraphicsStream.Create)
            from cleared in when(!held.Continues, IO.lift(held.State.Cleared)).As()
            select held.State);

    internal IO<HashMap<(int Operation, uint Role), IMTLResource>> Record(Seq<PlannedOperation> operations, object subject)
        => IO.lift(() => GraphicsSession.Of(Renderer).Bind(session => session.Record(Stream, operations, subject)));

    [Description("Records an operation of the native library: its plan, its record, the picture it writes and what stands in its other roles. It is as large as that picture unless a size is stated, and one that keeps goes on from the frame before")]
    internal IO<Unit> Record<T, TRole>(
        string planner, Func<PinnedMemory, T> record, (TRole Role, MPSImage Image) written, Seq<(TRole Role, PlannedSource Source)> read = default,
        Option<PixelExtent> size = default, bool keeps = false) where T : unmanaged where TRole : unmanaged
        => from extent in size.Match(Some: IO.pure, None: () => IO.lift(written.Image.Dimensions))
           from made in Record(planner, record, extent, [(written.Role, new PlannedSource(written.Image))], read, keeps ? Some<object>((planner, written.Role)) : None)
           select unit;

    [Description("Records an operation with several results. The library makes one whose role is empty and hands it back, held until the GPU ends. Keeps names what goes on from the frame before, and reached what the record itself reads by its address")]
    internal unsafe IO<HashMap<TRole, IMTLResource>> Record<T, TRole>(
        string planner, Func<PinnedMemory, T> record, PixelExtent size, Seq<(TRole Role, PlannedSource Source)> written, Seq<(TRole Role, PlannedSource Source)> read,
        Option<object> keeps = default, Seq<PlannedSource> reached = default) where T : unmanaged where TRole : unmanaged
        => from given in read.MapM(row => Standing(Unsafe.BitCast<TRole, uint>(row.Role), row.Source))
           from results in written.MapM(row => Standing(Unsafe.BitCast<TRole, uint>(row.Role), row.Source, filled: false))
           from named in reached.MapM(source => Standing(0u, source))
           from stream in keeps.Traverse(Kept).As()
           from made in Record([
               new PlannedOperation(BundledNativeLibrary.Export(planner), pins => (nint)pins.Of<T>(new[] { record(pins) }), size, given.Filter(static resource => resource.Object.IsSome) + results) {
                   Wanted = results.Fold(0UL, static (wanted, resource) => wanted | resource.Bit), Reached = named.Choose(static resource => resource.Object).Strict(), Stream = stream,
               },
           ], planner)
           select toHashMap(made.AsIterable().Map(static row => (Unsafe.BitCast<uint, TRole>(row.Key.Role), row.Value)));

    internal IO<PlannedResource> Standing(uint role, PlannedSource source, bool filled = true) {
        return source switch {
            Option<Picture> picture => picture.Traverse(Texture).As().Map(Textured),
            KernelResource resource => Argument(resource).Bind(argument => argument switch {
                Option<IMTLTexture> texture => IO.pure(Textured(texture)),
                KernelBuffer rows => rows switch {
                    BufferRange range => IO.pure(Placed(Some<IMTLResource>(range.Buffer)) with { Offset = range.Offset }),
                    BoundRecord<KernelSource> { Handles.IsEmpty: true, Bytes: var bytes } => IO.lift(() => Renderer.Textures.Leased<byte>(bytes.Span).Map(Stream.Resources.Hold))
                        .Map(lease => Placed(Some<IMTLResource>(lease.Buffer))),
                    BoundRecord<KernelSource> => IO.fail<PlannedResource>(Fault.Of(ImagingReason.Unsupported, (role, nameof(KernelRows.Stated)))),
                },
            }),
            Option<MPSImage> image => IO.pure(Textured(image.Map(static held => held.Texture))),
            MPSImage image => IO.pure(Textured(Some(image.Texture))),
            Option<IMTLTexture> texture => IO.pure(Textured(texture)),
            IMTLResource resource => IO.pure(Placed(Some(resource))),
        };

        PlannedResource Textured(Option<IMTLTexture> texture)
            => Placed(texture.Map(static held => (IMTLResource)held)) with { Version = texture.Filter(_ => filled).Map(VersionOf).IfNone(0UL) };

        PlannedResource Placed(Option<IMTLResource> held) => new(role, held, filled);
    }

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

    internal Fin<Unit> Finished(Option<IMTLTexture> root) {
        CommandStream stream = Stream.Settled();
        return stream.Output(_publishing.Map(work => work.Map(_ => ReleaseImages())), root, _order, (timing, outcome) => {
            _ = Interlocked.Or(ref _abandoned, outcome.IsSucc ? 0 : 1);
            ignore(Ended(outcome.IsSucc));
            ignore(outcome.IsFail ? _order.Iter(static held => held.Raised()) : unit);
            using IMTLSharedEvent? signal = Interlocked.Exchange(ref _signal, value: null);
            using Activity? active = Interlocked.Exchange(ref _span, value: null);
            (double gpuStart, double scheduleStart) = stream.FirstTimes.IfNone((timing.GpuStart, timing.ScheduleStart));
            double gpu = double.Max(timing.GpuEnd - gpuStart, 0d);
            double schedule = double.Max(timing.ScheduleEnd - scheduleStart, 0d);
            ignore(stream.Purpose is CommandPurpose.Own ? fun(() => MetalRenderer.RecordMetrics(gpu, schedule, outcome.IsSucc, _operation))() : unit);
            _ = active?.SetTag("metal.device", Renderer.Device.Name).SetTag("metal.stages", _stages).SetTag("metal.gpu.duration_s", gpu)
                .SetTag("metal.schedule.duration_s", schedule);
            ignore(outcome.IfFail(error => active.Failed(error)));
        });
    }

    private Error Refused(Node node, Error error)
        => Stream.Purpose is not CommandPurpose.Own && error.HasReason(MetalReason.Unsupported)
            ? _graph.Item(node.Digest).Match(Some: item => Fault.Of(MetalReason.Unsupported, item is KernelRun run ? run.Function : item.GetType(), inner: error), None: () => error)
            : error;

    private IO<Unit> Encoded(Node node, int stage)
        => from pins in IO.lift(() => Pin(node.Inputs))
           from made in Encoded(node).Ensuring(IO.lift(() => Unpin(node))).MapFail(error => Refused(node, error))
           select Recorded(node, made, stage);

    private IO<Made> Encoded(Node node)
        => node.Work switch {
            Work.Supplied supplied => Bound(supplied).Map(static texture => new Made(texture)),
            Work.Data { Source: PixelSource.Held held } => IO.lift(() => held.Resource.Texture(Stream.Resources)).Map(static texture => new Made(texture)),
            Work.Data data => Uploaded(node, data.Source).Map(static texture => new Made(texture)),
            Work.Cached cached => IO.pure(new Made(cached.Texture)),
            Work.FusedChain chain => Image(chain.Source).Bind(source => Published(node, source).Match(
                Some: target => Wrap(target).Bind(destination => Stitched(chain, source, destination, Deferred).Map(_ => destination)),
                None: () => Transform(node, chain.Source, Fin.Succ, (read, destination) => Stitched(chain, read, destination, identity)))).Map(static image => new Made(image)),
            Work.Layers layers => Transform(node, layers.Backdrop, Fin.Succ, (ground, destination) =>
                layers.Laid.MapM(layer => layer.Bound(Image)).Bind(laid => Passes.Layers.Draw(this, laid, ground, destination))).Map(static image => new Made(image)),
            Work.Kernel kernel =>
                (from reads in kernel.Reads.MapM(Handle)
                 from extent in kernel.Extent.Match(Some: static stated => IO.pure(stated), None: () => Sized(reads.Head.Map(static read => read.Texture)))
                 from image in Produced(node, extent, destination => Handles(kernel.Record, kernel.Record.Buffers).Bind(handles =>
                     kernel.Record.Encode(Stream, Some(destination.Texture).Cons(reads.Map(static read => Some(read.Texture))), Bound(handles))))
                 select new Made(image)).Bracket(),
            Work.Run run => Ran(node, run).Bracket(),
            Work.Planned { Stated.Outputs: var outputs, Plan: var plan } => this.Planned(node, plan, outputs),
            Work.Output output => IO.lift(() => Claimed(node, output)),
            Work.Render render => render.Encode(this, node),
        };

    [Description("Size of a picture, which an operation over it takes where it writes something of another")]
    internal IO<PixelExtent> Extent(Picture picture) => Texture(picture).Bind(static texture => Sized(Some(texture)));

    private static IO<PixelExtent> Sized(Option<IMTLTexture> texture)
        => IO.lift(texture.ToFin(Fault.Of(MetalReason.Missing, nameof(PixelExtent))).Bind(static read => PixelExtent.Validated((int)read.Width, (int)read.Height)));

    // --- [RUNS]

    private IO<Made> Ran(Node node, Work.Run run) {
        Option<Picture> first = run.Stated.Reads.Choose(static read => read is Picture pass ? Some(pass) : None).Head;
        return run.Stated.Outputs is [KernelOutput.Picture only]
            ? from extent in Shaped(only)
              from image in Produced(node, extent, destination => Issued([new KernelArgument(Some(destination.Texture))]), only.Channels)
              select new Made(image)
            : from outputs in run.Stated.Outputs.MapM(Stored)
              from issued in Issued(outputs.Map(static output => output switch {
                  TextureLease lease => new KernelArgument(Some(lease.Texture)),
                  IMTLTexture texture => new KernelArgument(Some(texture)),
                  BufferRange rows => new KernelArgument(new KernelBuffer(rows)),
              }).Strict())
              select new Made(outputs.Strict());

        IO<PixelExtent> Shaped(KernelOutput.Picture picture)
            => picture.Extent.Match(Some: static stated => IO.pure(stated), None: () => (picture.Like || first).Traverse(Texture).As().Bind(Sized));

        IO<Unit> Issued(Seq<KernelArgument> written)
            => from read in run.Stated.Reads.MapM(Argument)
               from handles in Handles(run.Record, read.Choose(static argument => argument is KernelBuffer rows ? Some(rows) : None).Strict())
               from issued in run.Record.Encode(Stream, written, read, Bound(handles))
               select issued;

        IO<RunOutput> Stored(KernelOutput output)
            => output switch {
                KernelOutput.Picture picture => Shaped(picture).Bind(extent => IO.lift(() => Renderer.Textures.Leased(extent, picture.Channels, TargetKind.Written)
                    .Map(lease => new RunOutput(Stream.Resources.Hold(lease))))),
                KernelOutput.Volume volume => IO.lift(() => {
                    using MTLTextureDescriptor shape = new() {
                        TextureType = MTLTextureType.k3D, PixelFormat = volume.Channels switch { 1 => MTLPixelFormat.R32Float, 2 => MTLPixelFormat.RG32Float, _ => MTLPixelFormat.RGBA32Float },
                        Width = (nuint)volume.Extent.Width, Height = (nuint)volume.Extent.Height, Depth = (nuint)volume.Depth,
                        StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
                    };
                    return Renderer.Textures.Leased(shape).Map(lease => new RunOutput(Stream.Resources.Hold(lease)));
                }),
                KernelOutput.Rows rows => Rented(nuint.Max(1, (nuint)rows.Count * (nuint)rows.Stride)).Map(static buffer => new RunOutput(new BufferRange(buffer))),
                KernelOutput.Updated updated => Changed(updated.Prior),
            };
    }

    private Fin<Made> Claimed(Node node, Work.Output output)
        => (_made.TryGetValue(output.Run, out Made made) && made is Seq<RunOutput> outputs ? outputs.At(output.Index) : None).ToFin(Fault.Of(MetalReason.Missing, output))
            .Bind(claimed => claimed switch {
                TextureLease lease => node.Key.Match(
                    Some: key => lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Shape)).Map(kept => new Made(Stream.Resources.Made(key, kept, node.Ancestors, node.Stamps))),
                    None: () => Fin.Succ(new Made(lease.Texture))),
                IMTLTexture texture => Fin.Succ(new Made(texture)),
                BufferRange rows => Fin.Succ(new Made(rows)),
            });

    private IO<RunOutput> Changed(KernelResource prior) {
        return prior switch {
            KernelRows.Held or KernelVolume.Held or Picture.Image { Source: PixelSource.Held } => Argument(prior).Bind(argument => IO.lift(Kept(argument))),
            Picture or KernelVolume.Written or KernelRows => from argument in Argument(prior)
                                                             from changed in Alone(prior) ? IO.lift(Kept(argument)) : Copied(argument)
                                                             select changed,
            _ => IO.fail<RunOutput>(Fault.Of(ImagingReason.Unsupported, prior.GetType())),
        };

        bool Alone(KernelResource read)
            => read is KernelRows.Written or KernelVolume.Written && _graph.Digest(read).ToOption().Bind(_readers.Find).Exists(static readers => readers is 1);

        static Fin<RunOutput> Kept(KernelArgument argument)
            => argument switch {
                Option<IMTLTexture> texture => texture.Map(static held => new RunOutput(held)).ToFin(Fault.Of(MetalReason.Missing, nameof(KernelOutput.Updated))),
                KernelBuffer rows => rows is BufferRange range ? new RunOutput(range) : Fault.Of(ImagingReason.Unsupported, nameof(KernelRows.Stated)),
            };
    }

    private IO<RunOutput> Copied(KernelArgument prior)
        => prior switch {
            Option<IMTLTexture> texture => from source in IO.lift(texture.ToFin(Fault.Of(MetalReason.Missing, nameof(KernelOutput.Updated))))
                                           from target in IO.lift(() => {
                                               using MTLTextureDescriptor shape = new() {
                                                   TextureType = source.TextureType, PixelFormat = source.PixelFormat, Width = source.Width, Height = source.Height, Depth = source.Depth,
                                                   ArrayLength = source.ArrayLength, StorageMode = MTLStorageMode.Private, Usage = MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite,
                                               };
                                               return Renderer.Textures.Leased(shape).Map(Stream.Resources.Hold);
                                           })
                                           from copied in Stream.Blit(blit => blit.Copy(source, 0, 0, target.Texture, 0, 0, source.ArrayLength, 1))
                                           select new RunOutput(target),
            KernelBuffer rows => from source in rows switch {
                BufferRange range => IO.pure((range.Buffer, range.Offset, Length: range.Buffer.Length - range.Offset)),
                BoundRecord<KernelSource> { Bytes: var bytes } => IO.lift(() => Renderer.Textures.Leased<byte>(bytes.Span).Map(Stream.Resources.Hold))
                    .Map(lease => (lease.Buffer, Offset: (nuint)0, Length: (nuint)bytes.Length)),
            }
                                 from target in Rented(source.Length)
                                 from copied in Stream.Blit(blit => blit.CopyFromBuffer(source.Buffer, source.Offset, target, 0, source.Length))
                                 select new RunOutput(new BufferRange(target)),
        };

    internal IO<KernelArgument> Argument(KernelResource read)
        => read switch {
            Picture pass => Texture(pass).Map(static texture => new KernelArgument(Some(texture))),
            KernelVolume volume => Volume(volume).Map(static texture => new KernelArgument(Some(texture))),
            KernelRows rows => Rows(rows).Map(static buffer => new KernelArgument(buffer)),
            _ => IO.pure(new KernelArgument(Option<IMTLTexture>.None)),
        };

    internal IO<IMTLTexture> Volume(KernelVolume volume)
        => volume switch {
            KernelVolume.Written => Texture(volume),
            KernelVolume.Held held => IO.lift(() => held.Resource.Texture(Stream.Resources)),
        };

    internal IO<KernelBuffer> Rows(KernelRows rows)
        => rows switch {
            KernelRows.Stated stated => IO.lift(KernelRecord.Sources(stated.Record)).Map(static record => new KernelBuffer(record)),
            KernelRows.Held held => IO.lift(() => held.Resource.Buffer(Stream.Resources)).Map(buffer => new KernelBuffer(new BufferRange(buffer, (nuint)held.Offset))),
            KernelRows.Written => Found(rows).Bind(static found => IO.lift(found.Made is BufferRange range ? Fin.Succ(new KernelBuffer(range)) : Fault.Of(MetalReason.Missing, nameof(KernelRows)))),
        };

    [Description("Copies what a reading asks for out of the commands, for it to be answered once they have ended")]
    internal IO<Unit> Read(KernelResource asked)
        => asked switch {
            Picture.Measured measured => Image(measured).Bind(image => Stream.Reading(measured, image)),
            KernelRows rows => Rows(rows).Bind(held => held is BufferRange range ? Stream.Reading(rows, range) : IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, nameof(KernelRows.Stated)))),
            _ => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, asked.GetType())),
        };

    [Description("Draws a picture into an image a pass holds, in the middle of the pass's own commands")]
    internal IO<Unit> Drawn(Picture picture, MPSImage destination)
        => from graph in IO.lift(() => PictureGraph.Lowered(picture, [], MetalRenderer.Contents, Stream.Pipelines.Stitchable, Renderer.Support))
           from root in IO.lift(() => graph.Digest(picture))
           from scope in IO.lift(() => new CommandScope(Renderer, Stream, None, graph, _operation, stages: 0, span: null, None) { _given = Some((root, destination)) })
           from drawn in (from encoded in scope.Encoded(graph.Compiled([], Stream.Resources.Found), picture)
                          from image in scope.Image(picture)
                          from placed in ReferenceEquals(image, destination) ? IO.pure(unit) : Dispatch(new KernelRecord(ShaderFunction.ImagingPresentCopy), destination, [image])
                          select placed).Bracket().Ensuring(IO.lift(scope.ReleaseImages))
           select drawn;

    private Option<IMTLTexture> Published(Node node, MPSImage source)
        => _published.Filter(output => node.Key.IsNone && output.Digest == node.Digest && (output.Target.Width, output.Target.Height) == (source.Width, source.Height))
            .Map(static output => output.Target);

    private IO<Unit> Deferred(IO<Unit> work) => IO.lift(() => ignore(_publishing = Some(work)));

    internal IO<MPSImage> Produced(Node node, PixelExtent extent, Func<MPSImage, IO<Unit>> encode, int channels = 4)
        => _given.Filter(given => given.Digest == node.Digest && (given.Image.Width, given.Image.Height) == ((nuint)extent.Width, (nuint)extent.Height)).Match(
            Some: static given => IO.pure(given.Image),
            None: () => node.Key.Match(
                Some: key => IO.lift(() => Renderer.Textures.Leased(extent, channels, node.Work.Target).Map(texture => Stream.Resources.Made(key, texture, node.Ancestors, node.Stamps))).Bind(Wrap),
                None: () => node.Readers > 0
                    ? Temporary(extent, node.Readers, channels).Map<MPSImage>(static image => image)
                    : IO.lift(() => Stream.Resources.Texture(extent, channels, node.Work.Target)).Bind(Wrap)))
            .Bind(destination => encode(destination).Map(_ => destination));

    [Description("Texture of whole numbers a node writes, which stands in no image")]
    internal IO<IMTLTexture> Numbered(Node node, PixelExtent extent, Func<IMTLTexture, IO<Unit>> encode)
        => IO.lift(() => Renderer.Textures.Leased(new TextureShape(extent, MTLPixelFormat.R32Uint, MTLTextureUsage.ShaderRead | MTLTextureUsage.ShaderWrite))
                .Map(lease => node.Key.Match(Some: key => Stream.Resources.Made(key, lease, node.Ancestors, node.Stamps), None: () => Stream.Resources.Hold(lease).Texture)))
            .Bind(texture => encode(texture).Map(_ => texture));

    internal IO<MPSImage> Transform(Node node, Picture input, Func<PixelExtent, Fin<PixelExtent>> sized, Func<MPSImage, MPSImage, IO<Unit>> encode)
        => from source in Image(input)
           from extent in IO.lift(source.Dimensions)
           from size in IO.lift(sized(extent))
           from image in Produced(node, size, destination => encode(source, destination))
           select image;

    [Description("States that a texture holds the same for as long as its number stays, which native code keeps what it prepares from it by")]
    private IMTLTexture Dated(IMTLTexture texture, UInt128 digest, UInt128 content = default) {
        _versions[texture.Handle] = (ulong)new XxHash128().Integer(digest).Integer(content).GetCurrentHashAsUInt128() | 1UL;
        return texture;
    }

    [Description("The number of a texture, taken from the one it is a view of where it has none of its own. 0 for one that can change")]
    private ulong VersionOf(IMTLTexture texture)
        => _versions.TryGetValue(texture.Handle, out ulong own) ? own : Optional(texture.ParentTexture).Map(VersionOf).Filter(static held => held is not 0UL)
            .Map(held => (ulong)new XxHash128().Integer(held).Integer((ulong)texture.ParentRelativeLevel).Integer((ulong)texture.ParentRelativeSlice).GetCurrentHashAsUInt128() | 1UL)
            .IfNone(0UL);

    [Description("States that a texture copied from others holds the same for as long as they do. It has to stand until the commands end")]
    internal IMTLTexture Following(IMTLTexture copy, Seq<IMTLTexture> sources) {
        Seq<ulong> versions = sources.Map(VersionOf).Strict();
        return versions.Exists(static version => version is 0UL)
            ? copy : Dated(copy, new XxHash128().Rows(versions, static (held, version) => held.Integer(version)).GetCurrentHashAsUInt128());
    }

    private Unit Recorded(Node node, Made made, int stage) {
        _made[node.Digest] = made;
        ignore(from texture in made switch { MPSImage image => Some(image.Texture), IMTLTexture held => Some(held), BufferRange or Seq<RunOutput> => None }
               from stated in node.Key.Map(static key => (key.Digest, key.Content))
                   || (node.Work is Work.Data { Source: PixelSource.Held { Resource.Version: var version } } ? version.Map(static digest => (Digest: digest, Content: UInt128.Zero)) : None)
               select Dated(texture, stated.Digest, stated.Content));
        Optional(_signal).Iter(shared => {
            ulong value = (ulong)(stage + 1);
            double fraction = (double)value / _stages;
            shared.NotifyListener(MTLSharedEventListener.SharedListener, value, (_, _) =>
                _progress.Filter(_ => Volatile.Read(ref _abandoned) is 0).Iter(reporter => reporter.Report(fraction)));
            Stream.Settled().EncodeSignal(shared, value);
        });
        return unit;
    }

    // --- [READ_COUNTS]

    private Unit Pin(Seq<UInt128> inputs) {
        _pinned = inputs.Choose(input => _made[input] is MPSTemporaryImage image ? Some(image) : None).Distinct()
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

    private IO<IMTLTexture> Bound(Work.Supplied work)
        => IO.lift(_frame.Bind(textures => textures.Bound(work)).ToFin(Fault.Of(MetalReason.Missing,
            work.Role.Match<object>(Some: static role => role, None: static () => nameof(Picture.Frame))))).Map(static found => found.Texture);

    private IO<IMTLTexture> Content(TextureKey key, IO<TextureLease> made)
        => IO.lift(() => Stream.Resources.Found(key)).Bind(found => found.Match(Some: static texture => IO.pure(texture), None: () => made.Map(texture =>
            Stream.Resources.Filled(key, texture)))).Map(texture => Dated(texture, key.Digest, key.Content));

    private IO<IMTLTexture> Uploaded(Node node, PixelSource source)
        => Content(node.Key.IfNone(TextureKey.Pass(node.Digest)), source switch {
            PixelSource.Frame held => IO.lift(() => Renderer.Textures.Leased(held.Data)),
            PixelSource.Deferred when Stream.Purpose is CommandPurpose.Lent => IO.fail<TextureLease>(Fault.Of(MetalReason.Unsupported, nameof(PixelSource.Deferred))),
            PixelSource.Deferred deferred => deferred.Opened.Bind(pixels => Renderer.Textures.Leased(pixels, Some(deferred.Key))).Bracket(),
        });

    internal IO<MPSImage> Table(PixelFrame table) => Table(table, table.Digest, held => Renderer.Textures.Leased(held));

    private IO<MPSImage> Table<T>(T table, UInt128 digest, Func<T, Fin<TextureLease>> uploaded) => Content(new TextureKey(typeof(T), digest), IO.lift(() => uploaded(table))).Bind(Wrap);

    private IO<(IMTLTexture Texture, Option<MPSImage> Image)> Handle(KernelSource source)
        => source switch {
            Picture pass => Found(pass).Bind(found => found.Made is MPSImage image ? IO.pure((image.Texture, Some(image))) : Texture(pass).Map(static texture => (texture, Option<MPSImage>.None))),
            MPSImage image => IO.pure((image.Texture, Some(image))),
            PixelFrame table => Table(table).Map(Shown),
            Fin<PixelFrame> table => IO.lift(table).Bind(Table).Map(Shown),
            Lut3D lattice => Table(lattice, TextureCache.Digest(lattice), Renderer.Textures.Leased).Map(Shown),
            Lut1D curve => Table(curve, TextureCache.Digest(curve), Renderer.Textures.Leased).Map(Shown),
            KernelVolume volume => Volume(volume).Map(static texture => (texture, Option<MPSImage>.None)),
        };

    private static (IMTLTexture Texture, Option<MPSImage> Image) Shown(MPSImage image) => (image.Texture, Some(image));

    // --- [ENCODING]

    internal IO<Unit> Dispatch(KernelRecord record, MPSImage destination, Seq<Option<MPSImage>> reads) => Dispatch(record, Some(destination).Cons(reads));

    internal IO<Unit> Dispatch(KernelRecord record, Seq<Option<MPSImage>> slots)
        => Reading([record], slots.Choose(identity).Strict(), handles => record.Encode(Stream, slots.Map(static slot => slot.Map(static image => image.Texture)), handles[0]));

    internal IO<Unit> Encode<T>(MPSImageEdgeMode edge, Func<IMTLDevice, T> create, MPSImage source, MPSImage destination) where T : MPSUnaryImageKernel
        => IO.lift(() => Renderer.MpsKernels.Encode(Stream.Settled(), edge, create, source, destination));

    internal IO<Unit> Encode(MPSUnaryImageKernel kernel, MPSImage source, MPSImage destination, UInt128 settings = default)
        => IO.lift(() => MpsKernelCache.Encoded(kernel, Stream.Settled(), new WorkKey(kernel.GetType().Name, settings), source, destination));

    internal IO<Unit> Copy(MPSImage source, MPSImage destination, PixelExtent extent) => Copy(destination, [(source, new Rectangle(0, 0, extent.Width, extent.Height), Point.Empty)]);

    internal IO<Unit> Copy(MPSImage destination, Seq<(MPSImage Source, Rectangle Region, Point Place)> parts)
        => Stream.Blit(blit => parts.Iter(part => blit.CopyFromTexture(
            part.Source.Texture, 0, 0, new MTLOrigin(part.Region.X, part.Region.Y, 0), new MTLSize(part.Region.Width, part.Region.Height, 1),
            destination.Texture, 0, 0, new MTLOrigin(part.Place.X, part.Place.Y, 0))));

    private IO<Unit> Stitched(Work.FusedChain chain, MPSImage source, MPSImage destination, Func<IO<Unit>, IO<Unit>> issue) {
        KernelRecord record = KernelRecord.Stitched(chain.Steps, chain.Window);
        bool drawn = destination.Texture.Drawn;
        IO<Unit> compiled = drawn
            ? use(Stream.Drawing(record.Called(ShaderFunction.ImagingColorProgramDrawn), destination.PixelFormat)).Map(static _ => unit).Bracket()
            : use(Stream.Kernel(record)).Map(static _ => unit).Bracket();
        return compiled.Bind(_ => Reading([record], [source], handles => issue(drawn
            ? record.Draw(Stream, destination.Texture, source.Texture, handles[0])
            : record.Encode(Stream, [Some(destination.Texture), Some(source.Texture)], handles[0]))));
    }

    private IO<Seq<(int Buffer, int Offset, IMTLTexture Texture, Option<MPSImage> Image)>> Handles(KernelRecord record, Seq<KernelBuffer> rows)
        => record.Stated(rows).Map(static (buffer, index) => buffer is BoundRecord<KernelSource> held ? held.Handles.Map(handle => (Buffer: index, handle.Offset, handle.Source)) : []).Bind(identity)
            .MapM(handle => Handle(handle.Source).Map(found => (handle.Buffer, handle.Offset, found.Texture, found.Image)));

    private static Seq<(int Buffer, int Offset, IMTLTexture Texture)> Bound(Seq<(int Buffer, int Offset, IMTLTexture Texture, Option<MPSImage> Image)> handles)
        => handles.Map(static handle => (handle.Buffer, handle.Offset, handle.Texture)).Strict();

    private IO<Unit> Reading(Seq<KernelRecord> steps, Seq<MPSImage> inputs, Func<Seq<Seq<(int Buffer, int Offset, IMTLTexture Texture)>>, IO<Unit>> encode)
        => from handles in steps.MapM(step => Handles(step, step.Buffers))
           from issued in encode(handles.Map(Bound))
           from _ in IO.lift(() => (inputs + handles.Bind(static held => held.Choose(static handle => handle.Image))).Distinct().Iter(image => Read(image)))
           select issued;
}
